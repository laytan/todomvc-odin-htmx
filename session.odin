#+feature using-stmt
package main

import "base:runtime"

import "core:encoding/base32"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:nbio"
import "core:net"
import "core:strconv"
import "core:sync"
import "core:time"

import http "core:http/server"

Session :: struct {
	list:		   [dynamic]^Todo,
	completed:	   int,
	last_activity: time.Time,
}

Sessions :: struct {
	entries:			map[string]^Session,
	registered_cleaner: bool,
	mu:					sync.RW_Mutex,
}

@(private = "file")
sessions: Sessions

/*
Makes sure every request has a valid session.
*/
session_middleware :: proc(using ctx: ^http.Ctx, next: []http.Handler) {
	session := session_get(ctx)
	if session != nil {
		http.handle(next, ctx)
		return
	}

	// Creates a random string of characters to represent this session.
	id: [16]byte
	n := rand.read(id[:])
	assert(n == 16)
	sid := base32.encode(id[:])

	session = new(Session)
	session.last_activity = time.now()
	{
		sync.guard(&sessions.mu)
		sessions.entries[sid] = session

		if !sessions.registered_cleaner {
			sessions.registered_cleaner = true
			sessions_register_cleaner()
		}
	}

	err := http.set_cookie(ctx, {name = "session", value = string(sid), path = "/"})
	ensure(err == nil)

	// Make the browser make the request again, this time with the session set.
	// Probably not the greatest way of doing this lol.
	http.set_header(ctx, .Location, INDEX)
	res.status = .Found
	http.respond(ctx)
}

/*
Periodically checks for inactive sessions and deletes them.
*/
sessions_register_cleaner :: proc() {
	CLEAN_INTERVAL :: time.Hour
	INACTIVE_TIME  :: time.Hour * 3

	clean_sessions :: proc(_: ^nbio.Operation) {
		nbio.timeout(CLEAN_INTERVAL, clean_sessions)

		now := nbio.now()

		sync.guard(&sessions.mu)
		for sid, session in sessions.entries {
			if time.diff(session.last_activity, now) < INACTIVE_TIME {
				continue
			}

			log.infof("Deleting inactive session: %s", sid)

			for todo in session.list {
				delete(todo.title)
				free(todo)
			}

			delete(session.list)
			free(session)
			delete_key(&sessions.entries, sid)
			delete(sid)
		}
	}

	nbio.timeout(CLEAN_INTERVAL, clean_sessions)
}

/*
Gets the session out of the request cookies.
*/
session_get :: proc(using ctx: ^http.Ctx) -> ^Session {
	session, ok := http.get_cookie(ctx, "session")
	if !ok do return nil

	sync.shared_guard(&sessions.mu)
	s := sessions.entries[session]
	if s != nil do s.last_activity = nbio.now()
	return s
}

Item :: struct {
	todo:  ^Todo,
	index: int,
}
session_get_todo :: proc(session: ^Session, id: int) -> Maybe(Item) {
	for todo, i in session.list {
		if todo.id == id do return Item{todo, i}
	}
	return nil
}


/*
A middleware that logs requests.

If no `context.logger` is set up, it is logged to stderr.

Rather than providing tons of configuration options,
you are encouraged to copy+paste the implementation allowing you to configure it exactly as wanted.
*/
logged :: proc(ctx: ^http.Ctx, next: []http.Handler) {
	http.response_defer(ctx, nbio.now(), _logged_write)

	http.handle(next, ctx)

	_logged_write :: proc(ctx: ^http.Ctx, start: time.Time) {
		status_buf: [20]byte
		status := http.status_string(ctx.res.status)
		if status == "" {
			status = strconv.write_int(status_buf[:], i64(ctx.res.status), 10)
		}

		if context.logger.procedure == runtime.default_logger_proc {
			date: [http.DATE_LENGTH]byte
			http.date_write(date[:], nbio.now())
			fmt.eprintfln(
				"[%v] %q %v - %v %q %v.%v -> %v %m %v",
				string(date[:]),
				http.get_header(ctx, .User_Agent),
				net.endpoint_to_string(http.remote_endpoint(ctx), http.transaction_allocator(ctx)),
				http.method_string(ctx.req.line.method),
				ctx.req.line.target,
				ctx.req.line.version.major,
				ctx.req.line.version.minor,
				status,
				ctx.res.sent,
				time.diff(start, nbio.now()),
			)
		} else {
			context.logger.options -= {.Line, .Short_File_Path, .Long_File_Path, .Procedure}
			log.infof(
				"%q %v - %v %q %v.%v -> %v %m %v",
				http.get_header(ctx, .User_Agent),
				net.endpoint_to_string(http.remote_endpoint(ctx), http.transaction_allocator(ctx)),
				http.method_string(ctx.req.line.method),
				ctx.req.line.target,
				ctx.req.line.version.major,
				ctx.req.line.version.minor,
				status,
				ctx.res.sent,
				time.diff(start, nbio.now()),
			)
		}
	}
}
