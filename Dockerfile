FROM mcr.microsoft.com
WORKDIR /app
COPY . .
EXPOSE 8080
CMD ["pwsh", "-File", "./server.ps1"]
