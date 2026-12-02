# syntax=docker/dockerfile:1
#
# Multi-stage CI build for TodoItems. The runtime image is TodoItems.Api/Dockerfile and is NOT touched.
#
# One command builds the image and runs it (restore, compile, test, publish, migration script):
#
#   docker compose -f docker-compose.build.yml run --build --rm ci
#
# Afterwards: ./TestResults/*.trx and ./artifacts/{todoItemsApi,SQL}  (the artifacts only if the tests passed).
#
# Copy-based: the sources come from the Windows working folder, not from Git. Line endings, case-sensitive
# environment variables and native dependencies behave like on Linux, but folders that differ only in casing
# are already merged on NTFS, so casing bugs do NOT fail here. Use a dev container volume for that.

ARG BUILD_CONFIGURATION=Release

# ---------------------------------------------------------------- build
# global.json pins the SDK (11.0.100, latestPatch), so a drifting image tag fails the build instead of changing it.
FROM mcr.microsoft.com/dotnet/sdk:11.0 AS build
ARG BUILD_CONFIGURATION
WORKDIR /src
ENV DOTNET_NOLOGO=true \
    DOTNET_SKIP_FIRST_TIME_EXPERIENCE=true \
    DOTNET_CLI_TELEMETRY_OPTOUT=true
COPY . .
RUN dotnet restore TodoItems.slnx --locked-mode
RUN dotnet build TodoItems.slnx --no-restore --configuration ${BUILD_CONFIGURATION}

# ---------------------------------------------------------------- idempotent SQL script (database artifact)
FROM build AS sql
ARG BUILD_CONFIGURATION
WORKDIR /src/TodoItems.Api
RUN dotnet tool restore
# ASPNETCORE_ENVIRONMENT=DUMMY: so the script is not generated against the InMemory database.
RUN ASPNETCORE_ENVIRONMENT=DUMMY dotnet ef migrations script \
      --output /dist/SQL/db.sql --idempotent \
      --project TodoItems.Api.csproj --context TodoDb \
      --no-build --configuration ${BUILD_CONFIGURATION}

# ---------------------------------------------------------------- publish (API artifact)
FROM build AS publish
ARG BUILD_CONFIGURATION
RUN dotnet publish TodoItems.Api/TodoItems.Api.csproj \
      --no-restore --no-build --configuration ${BUILD_CONFIGURATION} --nologo \
      --output /dist/todoItemsApi

# ---------------------------------------------------------------- ci: what `docker run` executes
# Tests run when the container starts (not in a RUN), for two reasons:
#  - the integration tests start SQL Server through Testcontainers, which needs the Docker socket;
#  - a failing test must still leave the .trx files on the host.
FROM build AS ci
ARG BUILD_CONFIGURATION
ENV BUILD_CONFIGURATION=${BUILD_CONFIGURATION}
COPY --from=publish /dist/todoItemsApi /dist/todoItemsApi
COPY --from=sql /dist/SQL /dist/SQL
# The sed strips CR characters, in case a Windows checkout turned this file into CRLF.
COPY --chmod=755 <<'EOF' /usr/local/bin/ci.sh
#!/bin/sh
dotnet test TodoItems.slnx --no-build --nologo --configuration "$BUILD_CONFIGURATION" \
  --logger trx --results-directory /results
rc=$?
# Artifacts only leave the container when the tests passed.
if [ "$rc" -eq 0 ]; then cp -r /dist/. /out/; fi
# Hand the files back to the user who started the container (HOST_UID/HOST_GID, optional).
if [ -n "$HOST_UID" ]; then chown -R "$HOST_UID:${HOST_GID:-$HOST_UID}" /results /out; fi
exit $rc
EOF
RUN sed -i 's/\r$//' /usr/local/bin/ci.sh
CMD ["/usr/local/bin/ci.sh"]
