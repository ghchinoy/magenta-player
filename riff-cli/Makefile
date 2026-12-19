# riff-cli Makefile — magenta-riff Go CLI

BINARY := bin/magenta-riff

.PHONY: build test vet fmt clean

build:
	mkdir -p bin
	go build -o $(BINARY) .

test:
	go test -v ./...

vet:
	go vet ./...

fmt:
	gofmt -s -w .

clean:
	rm -rf bin
