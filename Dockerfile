# 1. Base image - slim Python variant (~120MB vs ~1GB for the full image).
#    The app uses only the standard library, so nothing in the fat image is needed.
FROM python:3.12-slim

# 2. Metadata - identifies the image; has no runtime effect.
LABEL maintainer="srilakshmi" \
      description="DevOps Task Board - lightweight Python web app"

# 3. Python runtime settings:
#    - PYTHONDONTWRITEBYTECODE=1 : no .pyc files, keeps the image clean
#    - PYTHONUNBUFFERED=1        : logs go to stdout/stderr immediately,
#                                  so `docker logs` / `kubectl logs` show them live
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# 4. Application directory inside the container
WORKDIR /app

# 5. Dependencies FIRST - this layer is cached; editing app.py does NOT
#    invalidate it, so rebuilds take seconds instead of minutes.
#    --no-cache-dir skips pip's download cache to keep the image small.
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# 6. Application code LAST - it changes most often.
#    app.py resolves ROOT from its own location, so index.html and static/
#    must sit next to it in /app.
COPY devops-task-board/app.py devops-task-board/index.html ./
COPY devops-task-board/static/ ./static/

# 7. Run as a dedicated non-root user (readme requirement).
#    Port 8080 is >1024, so no root privilege is needed to bind it.
RUN addgroup --system app && adduser --system --ingroup app app
USER app

# 8. Documentation only - declares the listening port; actual publishing
#    happens at `docker run -p 8080:8080`.
EXPOSE 8080

# 9. Startup command - exec form so Python runs directly as PID 1 and
#    receives SIGTERM properly (graceful shutdown in Kubernetes).
CMD ["python", "app.py"]
