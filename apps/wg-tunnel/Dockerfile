FROM golang:1.22-alpine AS builder

WORKDIR /src
COPY go.mod ./
COPY *.go ./

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/wg-tunnel .

FROM alpine:3.24
RUN apk update && apk --no-cache add \
    ca-certificates \
    iproute2 \
    iptables \
    wireguard-tools-wg \
    wireguard-go \
    curl \
    jq

COPY --from=builder /out/wg-tunnel /usr/local/bin/wg-tunnel

EXPOSE 8090/tcp 51820/udp
ENV PORT=8090
ENV WG_INTERFACE=wg0
ENV WG_LISTEN_PORT=51820
ENTRYPOINT ["/usr/local/bin/wg-tunnel"]
