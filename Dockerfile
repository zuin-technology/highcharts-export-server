FROM dhi.io/node:24.23.0-0-sfw-dev AS base
ENV PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium \
    PUPPETEER_SKIP_DOWNLOAD=true
RUN apt-get update && \
    apt-get -y -o DPkg::Options::="--force-confnew" upgrade && \
    apt-get install -y --no-install-recommends \
      chromium=159.0.8154.107-0 \
      fonts-noto-cjk=1:20240730+repack1-1+deb13u0+dhi0 \
      fonts-noto-color-emoji=2.051-0+deb13u1+dhi0 \
      wget=1.25.0-2+deb13u0+dhi3 && \
    apt-get autoclean && \
    apt-get autoremove -y && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* && \
    mkdir -p /app && \
    chown -R node:node /app
USER node
WORKDIR /app
COPY config.json chart-config.json package.json package-lock.json /app/
RUN npm ci && \
    npx highcharts-export-server --noLogo true --infile chart-config.json --type png --loadConfig config.json

FROM base AS dev
ENV OTHER_NO_LOGO=true SERVER_ENABLE=true SERVER_PORT=8080
ENTRYPOINT ["npx", "highcharts-export-server", "--loadConfig", "config.json"]

FROM base AS prod
ENV LOGGING_LEVEL=2 OTHER_NO_LOGO=true SERVER_ENABLE=true SERVER_PORT=8080
ENTRYPOINT ["npx", "highcharts-export-server", "--loadConfig", "config.json"]