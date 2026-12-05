FROM node:20-alpine AS build
WORKDIR /src
COPY package.json ./
RUN npm install
COPY . .
RUN npm run build

FROM nginx:1.27-alpine
ENV APP_UPSTREAM=app:8000 \
    NGINX_RESOLVER=127.0.0.11 \
    HTTPS_PUBLIC_PORT=443 \
    TLS_CERT_FILE=/run/secrets/bekom_tls_cert \
    TLS_KEY_FILE=/run/secrets/bekom_tls_key
COPY nginx.conf.template /etc/nginx/templates/default.conf.template
COPY --from=build /src/dist /usr/share/nginx/html
EXPOSE 80 443