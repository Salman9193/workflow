// Production build (GKE): UI at https://workflow.sudokey.in, Keycloak at https://auth.sudokey.in.
// The FastAPI backend will be served on the same origin under /api (see deploy/k8s/ingress.yaml).
export const environment = {
  production: true,
  keycloak: {
    url: 'https://auth.sudokey.in',
    realm: 'workflow-engine',
    clientId: 'workflow-engine-ui'
  },
  apiUrl: 'https://workflow.sudokey.in/api'
};
