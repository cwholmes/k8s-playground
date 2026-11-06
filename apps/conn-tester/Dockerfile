FROM golang:1.22-alpine AS builder

WORKDIR /src
COPY go.mod ./
COPY *.go ./

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/conn-tester .

FROM alpine:3.20
RUN apk --no-cache add ca-certificates
COPY --from=builder /out/conn-tester /usr/local/bin/conn-tester

EXPOSE 8080
ENV PORT=8080
ENTRYPOINT ["/usr/local/bin/conn-tester"]
