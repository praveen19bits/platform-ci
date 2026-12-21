# syntax=docker/dockerfile:1
# Shared Dockerfile for every Spring Boot service. Copy it into the service repo as-is.
# Requirements on the service: Maven build, <finalName>app</finalName> in pom.xml, port 8080.
#
# Base images are pinned by digest (immutable). Dependabot (docker ecosystem) opens PRs
# to bump them, and the Trivy image gate in CI decides if the new image is acceptable.

# ---------- build stage: compile and split the fat jar into layers ----------
FROM maven:3.10.2-eclipse-temurin-27@sha256:f290c21ed5f807f94c4d9cb4bfd7d73fa2be3b3905ee508130352935eea0e23f AS build
WORKDIR /workspace

# Dependencies first: this layer is cached until pom.xml changes
COPY pom.xml .
RUN --mount=type=cache,target=/root/.m2 mvn -B -q dependency:go-offline

COPY src ./src
# Tests already ran in the CI build-test job, so skip them here
RUN --mount=type=cache,target=/root/.m2 mvn -B -q -DskipTests package \
 && java -Djarmode=tools -jar target/app.jar extract --layers --launcher --destination extracted

# ---------- runtime stage: distroless = no shell, no package manager, non-root ----------
FROM gcr.io/distroless/java21-debian13:nonroot@sha256:249e69f52732caa6fe4d316fbad209a624ca9652f9c3f61a0dfc91105bdee0e3
WORKDIR /app

# Least-changing layers first so image pulls reuse cached layers
COPY --from=build /workspace/extracted/dependencies/ ./
COPY --from=build /workspace/extracted/spring-boot-loader/ ./
COPY --from=build /workspace/extracted/snapshot-dependencies/ ./
COPY --from=build /workspace/extracted/application/ ./

# 65532 = "nonroot" user of distroless; matches runAsUser in the Helm chart
USER 65532:65532
EXPOSE 8080

# Size the heap from the container memory limit; crash fast on OOM so Kubernetes restarts the pod
ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=75 -XX:+ExitOnOutOfMemoryError"
ENTRYPOINT ["/usr/bin/java", "org.springframework.boot.loader.launch.JarLauncher"]
