client_max_body_size 50M;
# Proxy rules for backend microservices on edenahealth.ink
# Resolver interno de Docker: permite recargar nginx aunque algún contenedor
# todavía no esté levantado (se resuelve el nombre en cada petición).
resolver 127.0.0.11 valid=10s ipv6=off;

location /api/company/ {
    set $upstream_company company-services:9095;
    proxy_pass http://$upstream_company;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}

location /api/person/ {
    set $upstream_person ms-client-services:8081;
    proxy_pass http://$upstream_person;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}

location ~^/(api_integration|ws) {
    set $upstream_integration integration-service:9999;
    proxy_pass http://$upstream_integration;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}

location ~^/api/integration_ia/(.*)$ {
    set $upstream_integration_ia integration-service:9999;
    proxy_pass http://$upstream_integration_ia/api_integration/integration_ia/$1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}

location ~^/api/(auth|roles|usuarios|menus) {
    set $upstream_login login-services:9898;
    proxy_pass http://$upstream_login;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}

location ~^/api/(facturacion_electronica|monitor_facturacion_electronica|nota_credito|nota_debito) {
    set $upstream_facturacion facturacion-services:8199;
    proxy_pass http://$upstream_facturacion;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}

location ~^/api/(orders|contabilidad|health|reportes-clinicos|rips|seguimiento) {
    set $upstream_orders orders-services:8087;
    proxy_pass http://$upstream_orders;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}

location ~^/api/(parameters|modulos) {
    set $upstream_parameters parametros-services:10020;
    proxy_pass http://$upstream_parameters;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}

location ~^/api/(products|inventory) {
    set $upstream_products product-services:8084;
    proxy_pass http://$upstream_products;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}
