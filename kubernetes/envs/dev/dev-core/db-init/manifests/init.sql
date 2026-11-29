-- Brain's schema is owned by its Alembic migrations (Brain runs `alembic upgrade head`
-- at startup). This file only prepares the database itself.
-- seed.sql needs pgcrypto (digest, crypt, gen_salt).
CREATE EXTENSION IF NOT EXISTS pgcrypto;
