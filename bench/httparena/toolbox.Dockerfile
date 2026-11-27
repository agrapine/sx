# The container that runs HttpArena's scripts on zen. The server and the load
# generators join its network namespace, so the ports 8080 to 8443 of the
# host (gitea holds 8080 there) do not matter.
FROM docker:27-cli
RUN apk add --no-cache bash coreutils grep sed gawk curl python3 openssl procps iproute2 xxd findutils util-linux ncurses
