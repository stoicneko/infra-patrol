.PHONY: build test-go test-shell test demo clean

build:
	cd k8s-diag && go build -o ../bin/k8s-diag ./cmd/k8s-diag

test-go:
	cd k8s-diag && go test -v ./...

test-shell:
	bash host-patrol/tests/test_host_patrol.sh

test: test-go test-shell

demo:
	./patrol-all.sh --mock

clean:
	rm -rf bin/ reports/ k8s-diag/k8s-diag
