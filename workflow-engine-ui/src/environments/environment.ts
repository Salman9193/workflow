// Local development (ng serve on :4201, Keycloak from docker-compose on :3000)
export const environment = {
  production: false,
  keycloak: {
    url: 'http://localhost:3000',
    realm: 'workflow-engine',
    clientId: 'workflow-engine-ui'
  },
  // Requests to this origin get the Keycloak bearer token attached.
  apiUrl: 'http://localhost:8000'
};
