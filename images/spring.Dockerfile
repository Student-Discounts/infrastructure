FROM eclipse-temurin:25-jre AS runtime
RUN groupadd --system app && useradd --system --gid app --home-dir /app app
WORKDIR /app
COPY --chown=app:app app.jar /app/app.jar
USER app
ENTRYPOINT ["java", "-jar", "/app/app.jar"]

FROM runtime AS instrumented
COPY --chown=app:app opentelemetry-javaagent.jar /opt/otel/opentelemetry-javaagent.jar
