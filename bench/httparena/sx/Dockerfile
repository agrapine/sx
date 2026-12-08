# run-httparena-flow.sh builds `server` on the host (sx build --self-contained
# --opt 3) and copies it here before docker build.
FROM debian:bookworm-slim
COPY server /server
EXPOSE 8080 8081 8082 8443 8443/udp
CMD ["/bin/sh", "-c", "exec /server --loops $(nproc)"]
