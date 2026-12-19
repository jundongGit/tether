FROM node:22-slim AS build
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends python3 make g++ && rm -rf /var/lib/apt/lists/* && corepack enable
COPY relay/package.json relay/pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile
COPY relay/tsconfig.json ./
COPY relay/src ./src
RUN pnpm build && pnpm prune --prod

FROM node:22-slim
WORKDIR /app
ENV NODE_ENV=production PORT=8080 DATA_DIR=/data SITE_DIR=/app/site
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/dist ./dist
COPY relay/package.json ./
COPY site ./site
USER node
EXPOSE 8080
CMD ["node", "dist/index.js"]
