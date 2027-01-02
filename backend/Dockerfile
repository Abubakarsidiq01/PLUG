# Build from the repository root: the jar also packs files from contracts/.
#   docker build -f backend/Dockerfile .
FROM eclipse-temurin:21-jdk AS build
WORKDIR /src/backend
COPY backend/gradlew backend/settings.gradle backend/build.gradle ./
COPY backend/gradle gradle
RUN ./gradlew --no-daemon --version
COPY backend/config config
COPY backend/src src
COPY contracts ../contracts
RUN ./gradlew --no-daemon bootJar -x test && cp build/libs/plug-api-*-SNAPSHOT.jar /app.jar

FROM eclipse-temurin:21-jre
RUN useradd --system --uid 10001 plug
COPY --from=build /app.jar /app/app.jar
USER plug
EXPOSE 8080
# Sized for a 1 GB machine: heap 70%, the rest for metaspace, threads and buffers.
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=70", "-XX:+ExitOnOutOfMemoryError", "-jar", "/app/app.jar"]
