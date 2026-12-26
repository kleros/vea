# VeaScan Inbox Subgraph

## Deployments

The endpoints VeaScan queries are in [veascan-web/.env.public](../veascan-web/.env.public).

## Build

```bash
$ yarn

$ yarn codegen

$ yarn build
```

## Deployment to The Graph (hosted service)

### Authentication

Get an API key from the TheGraph.com, then authenticate.

```bash
$ yarn run graph auth --product hosted-service
```

### Deployment

```bash
yarn deploy
```
