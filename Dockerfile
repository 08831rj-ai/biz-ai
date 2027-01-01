FROM alpine:3.20
RUN apk add --no-cache ca-certificates less ncurses-terminfo-base krb5-libs libgcc libintl libssl3 libstdc++ tzdata userspace-rcu zlib icu-libs curl && apk add --no-cache --repository=https://alpinelinux.org powershell
WORKDIR /app
COPY . .
EXPOSE 8080
CMD ["pwsh", "-File", "./server.ps1"]
