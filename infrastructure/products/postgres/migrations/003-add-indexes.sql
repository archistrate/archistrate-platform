-- ---------------------------------------------------------------------------
-- 003-add-indexes.sql
-- Example index migration. Replace with your real schema objects. Guarded so
-- bootstrap does not fail before the referenced table exists. IDEMPOTENT.
-- ---------------------------------------------------------------------------

DO $$
BEGIN
  IF to_regclass('app.users') IS NOT NULL THEN
    CREATE INDEX IF NOT EXISTS idx_users_email ON app.users (email);
  END IF;
END
$$;

-- pgvector example: an embeddings table with an HNSW index for cosine search.
-- Requires the `vector` extension (enabled in 001-init.sql).
CREATE TABLE IF NOT EXISTS app.embeddings (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  content   text,
  embedding vector(1536)
);
ALTER TABLE app.embeddings OWNER TO appuser;

CREATE INDEX IF NOT EXISTS idx_embeddings_hnsw
  ON app.embeddings USING hnsw (embedding vector_cosine_ops);
