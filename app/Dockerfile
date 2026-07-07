# syntax=docker/dockerfile:1
FROM python:3.12-slim AS base

# Avoid interactive prompts, keep the image small, unbuffered logs.
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY main.py .
# Make the app file world-readable so the non-root user can import it
# (the source file mode in the build context may be restrictive).
RUN chmod 0644 main.py

# Run as an unprivileged user.
RUN useradd --system --uid 10001 appuser
USER appuser

EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
