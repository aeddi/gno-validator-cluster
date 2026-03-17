# ----- Builder stage
FROM    golang:1.24-alpine AS builder
ENV     GNOROOT="/gnoroot"
ARG     GNO_VERSION=master
ARG     GNO_REPO=gnolang/gno

RUN     apk add --no-cache git ca-certificates
RUN     git clone https://github.com/${GNO_REPO}.git /gnoroot
RUN     git -C /gnoroot checkout ${GNO_VERSION}

WORKDIR /gnoroot

RUN     go build -o /usr/local/bin/gnoland ./gno.land/cmd/gnoland

# ----- gnoland final stage
FROM    alpine:3
ENV     GNOROOT="/gnoroot"

RUN     apk add --no-cache ca-certificates

WORKDIR /gnoroot

COPY    --from=builder /usr/local/bin/gnoland /usr/local/bin/gnoland
COPY    --from=builder /gnoroot/gnovm/stdlibs /gnoroot/gnovm/stdlibs
COPY    --from=builder /gnoroot/gnovm/tests/stdlibs /gnoroot/gnovm/tests/stdlibs

COPY    docker/gnoland-entrypoint.sh /entrypoint.sh
RUN     chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
