# Static pure-Go build (modernc.org/sqlite needs no cgo). scratch is enough:
# the server opens no outbound TLS — clients arrive through lab's caddy — and
# runs as uid 1000 from compose's user:.
FROM golang:1.27 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -o /notes .

FROM scratch
COPY --from=build /notes /notes
EXPOSE 8790
ENTRYPOINT ["/notes"]
