-- Runs once, when the Docker volume is first initialised.
-- The app role must NOT be a superuser and must NOT have BYPASSRLS,
-- otherwise PostgreSQL row-level security (tenant isolation) is skipped.
-- CREATEDB only lets `prisma migrate dev` create its shadow database.
CREATE ROLE poultryos LOGIN PASSWORD 'poultryos' NOSUPERUSER NOBYPASSRLS CREATEDB;
CREATE DATABASE poultryos OWNER poultryos;
CREATE DATABASE poultryos_test OWNER poultryos;
