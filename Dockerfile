FROM ubuntu:latest

WORKDIR /odin

ENV PATH "$PATH:/odin"

RUN apt-get update && apt-get install -y git bash make llvm clang

RUN git clone --depth=1 https://github.com/laytan/Odin --branch=nbio-epoll . && \
	make

WORKDIR /app

COPY . .

RUN odin build vendor/temple/cli -out:./temple && ./temple . vendor/temple
RUN odin build . -o:speed -debug -out:todomvc

ENV INDEX=

EXPOSE 8080

CMD ["/app/todomvc"]
