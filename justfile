default:
  @just --list

check: fmt lint test

fmt:
  zig fmt --check build.zig src

lint:
  zig build lint

test:
  zig build test --summary all

run *args:
  zig build run -- {{args}}

nix-check:
  nix flake check -L

app:
  zig build app

icon:
  zig build icon

package:
  ./tools/package.sh dist
