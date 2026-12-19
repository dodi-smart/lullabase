# The same three lines a product uses (see README), with the base image as an argument.
ARG BASE=ghcr.io/dodi-smart/lullabase:3.7.0
FROM ${BASE}
COPY --chown=supabase:supabase supabase/ /app/supabase/
RUN lullabase prepare
