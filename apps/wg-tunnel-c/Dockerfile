FROM alpine:3.24 AS builder

RUN apk update && apk --no-cache add \
    build-base \
    linux-headers

WORKDIR /src
COPY Makefile *.h *.c ./

RUN make test && make all && strip wg-tunnel

FROM alpine:3.24
RUN apk update && apk --no-cache add \
    ca-certificates \
    iptables \
    wireguard-go \
    curl \
    jq

COPY --from=builder /src/wg-tunnel /usr/local/bin/wg-tunnel

EXPOSE 8090/tcp 51820/udp
ENV PORT=8090
ENV WG_INTERFACE=wg0
ENV WG_LISTEN_PORT=51820
ENTRYPOINT ["/usr/local/bin/wg-tunnel"]
