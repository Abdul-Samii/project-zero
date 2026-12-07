FROM golang:1.23-alpine AS build
WORKDIR /src
COPY go.mod main.go ./
RUN go mod tidy && CGO_ENABLED=0 go build -trimpath -o /zero .

FROM alpine:3.21
COPY --from=build /zero /usr/local/bin/zero
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/zero"]
