-- Расширение для векторного поиска (на случай, если ещё не активировано)
CREATE EXTENSION IF NOT EXISTS vector;

-- 1. Сырые отзывы + статус обработки (идемпотентность по review_id)
CREATE TABLE IF NOT EXISTS raw_reviews (
    review_id TEXT PRIMARY KEY,
    rating SMALLINT NOT NULL,
    app_version TEXT,
    created_at TIMESTAMPTZ,
    content TEXT NOT NULL,
    thumbs_up INTEGER DEFAULT 0,
    fetched_at TIMESTAMPTZ DEFAULT NOW(),
    status TEXT NOT NULL DEFAULT 'new'
        CHECK (status IN ('new', 'filtered_out', 'processed', 'needs_review', 'failed')),
    filter_reason TEXT
);

-- 2. Сгруппированные продуктовые проблемы (тикеты)
CREATE TABLE IF NOT EXISTS issues (
    id SERIAL PRIMARY KEY,
    title TEXT NOT NULL,
    category TEXT NOT NULL,
    severity TEXT NOT NULL CHECK (severity IN ('P0', 'P1', 'P2', 'P3')),
    canonical_summary TEXT NOT NULL,
    embedding vector(768),
    mentions_count INTEGER NOT NULL DEFAULT 1,
    tracker_issue_url TEXT,
    tracker_issue_number INTEGER,
    status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed')),
    first_seen_at TIMESTAMPTZ DEFAULT NOW(),
    last_seen_at TIMESTAMPTZ DEFAULT NOW()
);

-- 3. Связь «отзыв <-> классификация / проблема»
CREATE TABLE IF NOT EXISTS review_issue_links (
    id SERIAL PRIMARY KEY,
    review_id TEXT NOT NULL REFERENCES raw_reviews(review_id) ON DELETE CASCADE,
    issue_id INTEGER REFERENCES issues(id) ON DELETE SET NULL,
    category TEXT NOT NULL,
    severity TEXT,
    problem_summary TEXT,
    confidence NUMERIC(3, 2),
    similarity NUMERIC(4, 3),
    prompt_injection_suspected BOOLEAN DEFAULT FALSE,
    llm_reasoning TEXT,
    processed_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE (review_id)
);

-- 4. Логи запусков и ошибок пайплайна
CREATE TABLE IF NOT EXISTS pipeline_logs (
    id SERIAL PRIMARY KEY,
    workflow_name TEXT NOT NULL,
    execution_id TEXT,
    level TEXT NOT NULL CHECK (level IN ('info', 'warning', 'error')),
    node_name TEXT,
    message TEXT NOT NULL,
    meta JSONB,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

-- Индексы для быстрых выборок в дайджесте и поиске дублей
CREATE INDEX IF NOT EXISTS idx_raw_reviews_status ON raw_reviews(status);
CREATE INDEX IF NOT EXISTS idx_raw_reviews_created_at ON raw_reviews(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_issues_category_status ON issues(category, status);

CREATE OR REPLACE FUNCTION process_actionable_review(
    p_review_id TEXT,
    p_category TEXT,
    p_severity TEXT,
    p_summary TEXT,
    p_confidence NUMERIC,
    p_injection BOOLEAN,
    p_reasoning TEXT,
    p_embedding_text TEXT,
    p_threshold NUMERIC DEFAULT 0.82
)
RETURNS TABLE (
    out_issue_id INTEGER,
    out_is_new BOOLEAN,
    out_similarity NUMERIC,
    out_mentions_count INTEGER,
    out_title TEXT
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_embedding vector(768) := p_embedding_text::vector(768);
    v_issue_id INTEGER;
    v_similarity NUMERIC;
    v_mentions INTEGER;
    v_title TEXT;
    v_is_new BOOLEAN := FALSE;
BEGIN
    -- Защита от повторного ручного запуска ноды на том же отзыве
    IF EXISTS (SELECT 1 FROM review_issue_links WHERE review_id = p_review_id) THEN
        RETURN QUERY
        SELECT r.issue_id, FALSE, r.similarity, COALESCE(i.mentions_count, 0), COALESCE(i.title, r.problem_summary)
        FROM review_issue_links r
        LEFT JOIN issues i ON i.id = r.issue_id
        WHERE r.review_id = p_review_id;
        RETURN;
    END IF;

    -- Ищем ближайшую открытую проблему в той же категории
    SELECT
        i.id,
        ROUND((1 - (i.embedding <=> v_embedding))::numeric, 3),
        i.title
    INTO v_issue_id, v_similarity, v_title
    FROM issues i
    WHERE i.status = 'open'
      AND i.category = p_category
      AND i.embedding IS NOT NULL
    ORDER BY i.embedding <=> v_embedding ASC
    LIMIT 1;

    IF v_issue_id IS NOT NULL AND v_similarity >= p_threshold THEN
        -- Дубль найден: увеличиваем счётчик и поднимаем критичность, если новый отзыв жёстче (P0 < P1 < P2 < P3)
        UPDATE issues
        SET mentions_count = mentions_count + 1,
            severity = LEAST(severity, p_severity),
            last_seen_at = NOW()
        WHERE id = v_issue_id
        RETURNING mentions_count INTO v_mentions;
    ELSE
        -- Новая уникальная проблема
        v_is_new := TRUE;
        v_similarity := NULL;
        v_title := p_summary;

        INSERT INTO issues (title, category, severity, canonical_summary, embedding, mentions_count)
        VALUES (p_summary, p_category, p_severity, p_summary, v_embedding, 1)
        RETURNING id, mentions_count INTO v_issue_id, v_mentions;
    END IF;

    -- Привязываем отзыв к тикету
    INSERT INTO review_issue_links (
        review_id, issue_id, category, severity, problem_summary,
        confidence, similarity, prompt_injection_suspected, llm_reasoning
    )
    VALUES (
        p_review_id, v_issue_id, p_category, p_severity, p_summary,
        p_confidence, v_similarity, p_injection, p_reasoning
    )
    ON CONFLICT (review_id) DO NOTHING;

    -- Отмечаем сырой отзыв как обработанный
    UPDATE raw_reviews
    SET status = 'processed'
    WHERE review_id = p_review_id;

    RETURN QUERY SELECT v_issue_id, v_is_new, v_similarity, v_mentions, v_title;
END;
$$;