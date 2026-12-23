# Source from the checkout root. The benchmark machines use glibc.
build_grpc_sx() {
    local target=${TARGET:-aarch64-linux-gnu}
    local link=--self-contained
    if [[ $(uname -s) == Linux && $target == "$(uname -m)-linux-gnu" ]]; then
        link=--no-self-contained
    fi
    SX_STDLIB_PATH="$PWD/library" "${SX_BIN:-bin/sx}" build --target "$target" "$link" --opt 3 "$@"
}
