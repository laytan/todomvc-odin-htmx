#+feature using-stmt
package main

import "core:bytes"
import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:terminal"

import http "core:http/server"
import bt   "core:debug/trace"

// This comment is here to keep track of any issues, small or large I came across making this example.
// And if they are fixed.
//
// Breaking problems:
// [x] multiple templates should emit `else when`
// [x] every few requests the method is right after the title of the prev request
//
// [ ] an inline if cuts of the i of li in exmple: `<li {% if this.completed %}class="completed"{% end %}>`
//     can't replicate anymore, wtf?
//
// Usability problems:
// [x] responding twice is hard to catch (easy bug, need some assertion or error)
// [x] Getting the body is very verbose
//   [x] add automatic response options if type doesn't match
//   [x] req and res in the same struct passed to the handler maybe
// [x] There is no easy way to keep state or middleware-added parameters
// [x] something like `http.respond(res, .Ok, .Html)` would be good
// [x] parsing cookies out of a `Cookie: x=y; b=a;` header
// [ ] validation is painful
// [ ] good to have an official session middleware
// [ ] can we do something for csrf
// [x] very easy to mistakenly add a header to the request headers, should that even be allowed?
// [ ] helper stuff like `temple.into_buffer`, `temple.into_builder` which resizes and writes the template
// [x] have to fully specify status/content type namespace, is this an Odin "bug" we can fix?
// [x] for more performance, we should say, write your headers and status code, then write your body,
//     this way we make the Response.body buffer the actual buffer that gets send, instead of more copying.
// [x] net.IP4_Any should be the default address
// [x] lots of logs, new connection should be a debug log

Todo :: struct {
    id:        int,
    title:     string,
    completed: bool,
}

INDEX: string

main :: proc() {
    INDEX = os.lookup_env("INDEX", context.allocator) or_else "http://localhost:8080"

    context.logger = log.create_console_logger(
        .Info,
        log.Options{.Level, .Time, .Short_File_Path, .Line, .Terminal_Color, .Thread_Id},
    )

    // bt.register_segfault_handler()
    context.assertion_failure_proc = bt.assertion_failure_proc

	global    := http.router_make(context.allocator)
	sessioned := http.router_make(context.allocator)

    // Health check.
    http.route_get(&global, "/health", proc(using ctx: ^http.Ctx) {
		res.status = .OK
        http.respond(ctx)
    })


	http.route_all(&global, "*", session_middleware, http.body_parser, http.router(&sessioned))

    // Listing, with filtering.
    http.route_get(&sessioned,    "/",                handler_index)
    http.route_get(&sessioned,    "/active",          handler_index)
    http.route_get(&sessioned,    "/completed",       handler_index)

    // Deletes all completed.
    http.route_delete(&sessioned, "/todos/completed", handler_clean)

    // Toggles all.
    http.route_post(&sessioned,   "/todos/toggle",    handler_toggle)

    // Creates one.
    http.route_post(&sessioned,   "/todos",           handler_create_todo)

    // Changes or deletes one.
    http.route_patch(&sessioned,  "/todos/:id",       handler_todo_patch)
    http.route_delete(&sessioned, "/todos/:id",       handler_delete_todo)

    // Static files, easiest is this:
    // http.route_get(&r, ".*", http.handler(proc(req: ^http.Request, res: ^http.Response) {
    //  http.respond_dir(res, "/", "static", req.url.path)
    // }))

    STATIC_CACHE_CONTROL :: "public, max-age=604800"

    // Faster and more portable (files are in the executable) is this:
    http.route_get(&global, "/favicon.ico", proc(using ctx: ^http.Ctx) {
		http.set_header(ctx, .Cache_Control, STATIC_CACHE_CONTROL)
        http.respond_file_content(ctx, "favicon.ico", #load("static/favicon.ico"))
    })
    http.route_get(&global, "/htmx@1.9.5.min.js", proc(using ctx: ^http.Ctx) {
		http.set_header(ctx, .Cache_Control, STATIC_CACHE_CONTROL)
        http.respond_file_content(ctx, "htmx@1.9.5.min.js", #load("static/htmx@1.9.5.min.js"))
    })
    http.route_get(&global, "/todomvc-app-css@2.4.2-index.css", proc(using ctx: ^http.Ctx) {
		http.set_header(ctx, .Cache_Control, STATIC_CACHE_CONTROL)
        http.respond_file_content(ctx, "todomvc-app-css@2.4.2-index.css", #load("static/todomvc-app-css@2.4.2-index.css"))
    })

    log.info("Listening on port 8080")
	server := http.server_make({
		address  = http.IP4_Any,
		port     = 8080,
		handlers = {logged, http.router(&global)},
	})

	terminal.set_termination_handler(proc "contextless" (user_data: rawptr) -> bool {
		return http.shutdown_async((^http.Server)(user_data))
	}, &server)

    err := http.listen_and_serve(&server)
    fmt.assertf(err == nil, "Server error: %v", err)
}

Page :: enum {
    All,
    Active,
    Completed,
}

page_parse :: proc(val: string) -> Page {
    switch strings.trim_prefix(val, "/") {
    case "active":    return .Active
    case "completed": return .Completed
    case:             return .All
    }
}

handler_index :: proc(using ctx: ^http.Ctx) {
    session := session_get(ctx)
	_, is_htmx := http.get_header(ctx, "HX-Request")
    respond_list(ctx, !is_htmx, session, page_parse(http.route_target(ctx)))
}

handler_create_todo :: proc(using ctx: ^http.Ctx) {
	plain, bok := http.body_parser_collect(ctx)
	body, eok  := http.body_url_encoded(string(plain))
	if !bok || !eok {
		log.warnf("Invalid body: %q", plain)
		res.status = .Unprocessable_Content
		http.respond(ctx)
		return
	}

	title := body["title"]
	if title == "" {
		res.status = .Unprocessable_Content
		http.respond(ctx)
		return
	}

	@(static)
	_id: int
	tid := sync.atomic_add(&_id, 1)

	session := session_get(ctx)

	todo := new(Todo)
	todo.id = tid
	todo.title = strings.clone(title)

	append(&session.list, todo)

	b: bytes.Buffer
	bytes.buffer_init_allocator(&b, 0, tmpl_todo.approx_bytes + tmpl_count.approx_bytes, context.temp_allocator)
	w := bytes.buffer_to_stream(&b)

	// Don't want to show the item when we are on the /completed page.
	url := http.get_header(ctx, "HX-Current-Url")
	switch page_parse(url) {
	case .All, .Active:
		if _, terr := tmpl_todo.with(w, todo); terr != nil {
			log.error(terr)
			res.status = .Internal_Server_Error
			http.respond(ctx)
			return
		}

	case .Completed:
	}

	if _, cerr := tmpl_count.with(w, count(session)); cerr != nil {
		log.error(cerr)
		res.status = .Internal_Server_Error
		http.respond(ctx)
		return
	}

	res.status = .OK
	http.respond_html(ctx, bytes.buffer_to_string(&b))
	return
}

handler_todo_patch :: proc(using ctx: ^http.Ctx) {
	plain, bok := http.body_parser_collect(ctx)
	body, eok  := http.body_url_encoded(string(plain))
	if !bok || !eok {
		log.warnf("Invalid body: %q", plain)
		res.status = .Unprocessable_Content
		http.respond(ctx)
		return
	}

	id, id_ok := http.route_param_int(ctx, "id")
	if !id_ok {
		res.status = .Unprocessable_Content
		http.respond(ctx)
		return
	}
	assert(id >= 0)

	title, has_title := body["title"]
	if has_title && title == "" {
		res.status = .Unprocessable_Content
		http.respond(ctx)
		return
	}

	completed := (body["completed"] or_else "off") == "on"

	session := session_get(ctx)
	item, found := session_get_todo(session, id).?
	if !found {
		res.status = .Not_Found
		http.respond(ctx)
		return
	}
	todo := item.todo

	{ // Updating.

		// Reactivated the item.
		if todo.completed && !completed {
			session.completed -= 1
		}

		// Completed the item.
		if !todo.completed && completed {
			session.completed += 1
		}

		todo.completed = completed

		if has_title do todo.title = strings.clone(title)
	}

	{ // Rendering.
		// Only show the new item if it needs to be on the current page.
		show_item: bool
		url := http.get_header(ctx, "HX-Current-Url")
		switch page_parse(url) {
		case .All:       show_item = true
		case .Completed: show_item = todo.completed
		case .Active:    show_item = !todo.completed
		}

		b: bytes.Buffer
		bytes.buffer_init_allocator(&b, 0, tmpl_todo.approx_bytes + tmpl_count.approx_bytes, context.temp_allocator)
		w := bytes.buffer_to_stream(&b)

		// Out of bounds update the footer.
		if _, cerr := tmpl_count.with(w, count(session)); cerr != nil {
			log.error(cerr)
			res.status = .Internal_Server_Error
			http.respond(ctx)
			return
		}
		if show_item {
			if _, terr := tmpl_todo.with(w, todo); terr != nil {
				log.error(terr)
				res.status = .Internal_Server_Error
				http.respond(ctx)
				return
			}
		}

		res.status = .OK
		http.respond_html(ctx, bytes.buffer_to_string(&b))
	}
}

handler_delete_todo :: proc(using ctx: ^http.Ctx) {
	id, id_ok := http.route_param_int(ctx, "id")
	if !id_ok {
		res.status = .Unprocessable_Content
		http.respond(ctx)
		return
	}
	assert(id >= 0)

    session := session_get(ctx)
    if item, found := session_get_todo(session, id).?; found {
        if item.todo.completed {
            session.completed -= 1
        }

        delete(item.todo.title)
        unordered_remove(&session.list, item.index)
        free(item.todo)
    }

	b: bytes.Buffer
	bytes.buffer_init_allocator(&b, 0, tmpl_count.approx_bytes, context.temp_allocator)
	w := bytes.buffer_to_stream(&b)

    if _, err := tmpl_count.with(w, count(session)); err != nil {
		log.error(err)
		res.status = .Internal_Server_Error
		http.respond(ctx)
		return
	}

	res.status = .OK
	http.respond_html(ctx, bytes.buffer_to_string(&b))
}

handler_toggle :: proc(using ctx: ^http.Ctx) {
    session := session_get(ctx)

    all_completed := len(session.list) == session.completed
    for todo in session.list {
        switch {
        case  todo.completed &&  all_completed: session.completed -= 1
        case !todo.completed && !all_completed: session.completed += 1
        }
        todo.completed = !all_completed
    }

	url  := http.get_header(ctx, "HX-Current-Url")
	page := page_parse(url)
    respond_list(ctx, false, session, page)
}

handler_clean :: proc(using ctx: ^http.Ctx) {
    session := session_get(ctx)

    for todo, i in session.list {
        if todo.completed {
            session.completed -= 1
            delete(todo.title)
            unordered_remove(&session.list, i)
            free(todo)
        }
    }

	url  := http.get_header(ctx, "HX-Current-Url")
	page := page_parse(url)
    respond_list(ctx, false, session, page)
}

respond_list :: proc(using ctx: ^http.Ctx, full_page: bool, session: ^Session, page: Page) {
    l: List
    l.count     = count(session)
    l.count.oob = false
    l.page      = page
    l.todos     = session.list[:]

    slice.sort_by(session.list[:], proc(a, b: ^Todo) -> bool {return a.id > b.id})

    // Apply filtering.
    if page == .Active || page == .Completed {
        n := l.count.completed if page == .Completed else l.count.active
        filtered := make([dynamic]^Todo, 0, n, context.temp_allocator)
        defer l.todos = filtered[:]

        for todo in session.list {
            if todo.completed && page == .Completed {
                append(&filtered, todo)
            } else if !todo.completed && page == .Active {
                append(&filtered, todo)
            }
        }
    }

    tmpl := tmpl_index if full_page else tmpl_list

	b: bytes.Buffer
	bytes.buffer_init_allocator(&b, 0, tmpl.approx_bytes, context.temp_allocator)
	w := bytes.buffer_to_stream(&b)

    if _, err := tmpl.with(w, l); err != nil {
		log.error(err)
		res.status = .Internal_Server_Error
		http.respond(ctx)
		return
	}

	res.status = .OK
	http.respond_html(ctx, bytes.buffer_to_string(&b))
}
