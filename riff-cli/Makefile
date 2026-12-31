# riff-cli Makefile — magenta-riff Go CLI

BINARY := bin/magenta-riff

VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
COMMIT  ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo none)
DATE    ?= $(shell date -u +%Y-%m-%dT%H:%M:%SZ)
LDFLAGS := -s -w \
	-X github.com/ghchinoy/magenta-player/riff-cli/cmd.Version=$(VERSION) \
	-X github.com/ghchinoy/magenta-player/riff-cli/cmd.Commit=$(COMMIT) \
	-X github.com/ghchinoy/magenta-player/riff-cli/cmd.Date=$(DATE)

.PHONY: build test vet fmt clean

build:
	mkdir -p bin
	go build -ldflags "$(LDFLAGS)" -o $(BINARY) .

test:
	go test -race -v ./...

vet:
	go vet ./...

fmt:
	gofmt -s -w .

clean:
	rm -rf bin
