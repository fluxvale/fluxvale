default:
    @just --list

check:
    cd apps/platform && mix ci

test:
    cd apps/platform && mix test

fmt:
    cd apps/platform && mix format
