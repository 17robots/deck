set shell := ["bash", "-euo", "pipefail", "-c"]
dyn := env('DYN', 'mise exec -- dyn')
dcf := env('DCF', 'mise exec -- dcf')

deps:
    {{dyn}} get

check:
    {{dyn}} check .
    {{dyn}} check . --target aarch64-macos

vet:
    {{dyn}} vet .

test:
    {{dyn}} test core
    {{dyn}} test core --race
    {{dyn}} test core --check-memory --check-overflow

# The unit tests with every store on PostgreSQL (a throwaway container; needs podman or docker)
test-pg:
    ./scripts/test_pg.sh

build:
    mkdir -p build
    {{dyn}} build . --output build/deck

release:
    mkdir -p build
    {{dyn}} build . --release --output build/deck

fmt:
    {{dyn}} fmt .

# The recipe schema parses (dcf lsp completes deck.dcf against it)
schema:
    {{dcf}} schema schemas/deck.schema.dcf

# Live end-to-end suite: a real server and worker running dam (needs dam, git, curl, python3)
smoke: release
    ./scripts/smoke_local.sh ./build/deck
    ./scripts/smoke.sh ./build/deck
    ./scripts/smoke_basic.sh ./build/deck
    ./scripts/smoke_integrations.sh ./build/deck

# Several servers on one PostgreSQL database: failover, fencing, recovery (needs podman or docker)
smoke-ha: release
    ./scripts/smoke_ha.sh ./build/deck

# The example desk manifests against desk's workload schema (DESK_SCHEMAS: a desk checkout's schemas/)
example:
    for f in examples/*.desk.dcf; do {{dcf}} check "$f" --schema "${DESK_SCHEMAS:-../desk/schemas}/workload.schema.dcf"; done

# The documentation site (pure Dyn, site/) into build/site
site:
    mkdir -p build
    {{dyn}} build site --release --output build/deck-site
    ./build/deck-site . build/site

# Build the site and check its HTML, links and anchors, and the deck.dcf reference against the schema
site-check:
    mise exec -- python3 tests/site.py

lint:
    mise x actionlint@1.7.12 aqua:koalaman/shellcheck@0.11.0 -- actionlint
    mise x actionlint@1.7.12 aqua:koalaman/shellcheck@0.11.0 -- shellcheck scripts/*.sh
    # CI's lint job uses ubuntu-24.04's shellcheck 0.9.0, which reports notes 0.11.0 does not.
    mise x aqua:koalaman/shellcheck@0.9.0 -- shellcheck scripts/*.sh

verify: check vet test schema smoke lint site-check
