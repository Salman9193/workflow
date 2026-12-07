# ---- Build stage: produce an optimized Keycloak for PostgreSQL ----
FROM quay.io/keycloak/keycloak:26.8.2 AS builder

# Build-time options (baked into the optimized server)
ENV KC_DB=postgres
ENV KC_HEALTH_ENABLED=true
ENV KC_METRICS_ENABLED=true

RUN /opt/keycloak/bin/kc.sh build

# ---- Runtime stage ----
FROM quay.io/keycloak/keycloak:26.8.2
COPY --from=builder /opt/keycloak/ /opt/keycloak/

# Dev realm (localhost URLs + test users) for docker-compose.
# In Kubernetes this directory is replaced by the production realm
# mounted from deploy/k8s/keycloak/realm-workflow-engine.json.
COPY realm-export.json /opt/keycloak/data/import/realm-export.json

# Admin credentials and DB settings come from the environment at runtime,
# never from the image.
ENTRYPOINT ["/opt/keycloak/bin/kc.sh"]
CMD ["start", "--optimized", "--import-realm"]
