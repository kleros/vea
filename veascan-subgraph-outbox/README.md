# VeaScan Outbox Subgraph

## Deployments

The endpoints VeaScan queries are in [veascan-web/.env.public](../veascan-web/.env.public). The Sepolia and Chiado outbox subgraphs it names no longer exist and have to be deployed again.

## Build

```bash
$ yarn

$ yarn codegen

$ yarn build
```

## Switching between deployments

This script updates `subgraph.yml` by parsing the deployment artifacts in `../contracts/deployments`.

```bash
yarn update:sepolia

yarn update:chiado
```

## Deployment to The Graph (hosted service)

### Authentication

Get an API key from the TheGraph.com, then authenticate.

```bash
$ yarn run graph auth --product hosted-service
```

### Deployment

```bash
yarn deploy:sepolia
```

## Deployment to Chiado via GoldSky

### Authentication

Obtain an API key (paid service) or ask a project maintainer to run the deployment Github Action.

```bash
$ yarn run goldsky login
```

### Deployment

```bash
yarn deploy:chiado
```
