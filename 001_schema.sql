-- ================================================================
-- 다골프 회원권 관리 시스템 — Supabase 마이그레이션
-- Supabase SQL Editor에서 전체 실행 (한 번에 붙여넣기)
-- ================================================================

-- ──────────────────────────────────────────────
-- 1. 테이블
-- ──────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS executives (
  id          SERIAL PRIMARY KEY,
  name_ko     VARCHAR(50)  NOT NULL,
  name_en     VARCHAR(100),
  department  VARCHAR(100),
  is_active   BOOLEAN DEFAULT true,
  created_at  TIMESTAMP DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS reservations (
  id               SERIAL PRIMARY KEY,
  executive_id     INTEGER REFERENCES executives(id) ON DELETE SET NULL,
  reservation_date DATE NOT NULL,
  tee_time         TIME,                          -- UI에서 제거됨, nullable
  type             VARCHAR(20) CHECK (type IN ('weekday', 'weekend', 'event')) NOT NULL,
  status           VARCHAR(20) CHECK (status IN ('confirmed', 'pending', 'cancelled', 'completed')) DEFAULT 'pending',
  course           VARCHAR(100),
  notes            TEXT,
  credit_used      INTEGER DEFAULT 1,
  credit_deducted  BOOLEAN DEFAULT false,
  auto_confirmed   BOOLEAN DEFAULT false,
  created_at       TIMESTAMP DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS credit_log (
  id              SERIAL PRIMARY KEY,
  reservation_id  INTEGER REFERENCES reservations(id) ON DELETE CASCADE,
  executive_id    INTEGER REFERENCES executives(id) ON DELETE SET NULL,
  credits         INTEGER NOT NULL,
  reason          VARCHAR(200),
  logged_at       TIMESTAMP DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS events (
  id          SERIAL PRIMARY KEY,
  name        VARCHAR(200) NOT NULL,
  event_date  DATE NOT NULL,
  description TEXT,
  is_active   BOOLEAN DEFAULT true,
  created_at  TIMESTAMP DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS membership_config (
  id           SERIAL PRIMARY KEY,
  config_key   VARCHAR(50) UNIQUE NOT NULL,
  config_value VARCHAR(200) NOT NULL
);

-- ──────────────────────────────────────────────
-- 2. 기본 설정값
-- ──────────────────────────────────────────────
INSERT INTO membership_config (config_key, config_value) VALUES
  ('annual_credit_total',    '80'),
  ('weekday_monthly_limit',  '20'),
  ('weekend_monthly_limit',  '3'),
  ('weekend_saturday_limit', '2'),
  ('weekday_credit',         '1'),
  ('weekend_credit',         '2'),
  ('event_credit',           '1')
ON CONFLICT (config_key) DO NOTHING;

-- ──────────────────────────────────────────────
-- 3. Row Level Security (전체 허용 — 내부 전용 앱)
-- ──────────────────────────────────────────────
ALTER TABLE executives        ENABLE ROW LEVEL SECURITY;
ALTER TABLE reservations      ENABLE ROW LEVEL SECURITY;
ALTER TABLE credit_log        ENABLE ROW LEVEL SECURITY;
ALTER TABLE events            ENABLE ROW LEVEL SECURITY;
ALTER TABLE membership_config ENABLE ROW LEVEL SECURITY;

CREATE POLICY "anon_all" ON executives        FOR ALL TO anon USING (true) WITH CHECK (true);
CREATE POLICY "anon_all" ON reservations      FOR ALL TO anon USING (true) WITH CHECK (true);
CREATE POLICY "anon_all" ON credit_log        FOR ALL TO anon USING (true) WITH CHECK (true);
CREATE POLICY "anon_all" ON events            FOR ALL TO anon USING (true) WITH CHECK (true);
CREATE POLICY "anon_all" ON membership_config FOR ALL TO anon USING (true) WITH CHECK (true);

-- ──────────────────────────────────────────────
-- 4. 헬퍼 함수: 월별 예약 집계 (내부용)
-- ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION _get_month_stats(p_year INTEGER, p_month INTEGER)
RETURNS JSON
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_weekday   INTEGER;
  v_w_total   INTEGER;
  v_w_sat     INTEGER;
  v_w_sun     INTEGER;
  v_event     INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_weekday
  FROM reservations
  WHERE type = 'weekday' AND status != 'cancelled'
    AND EXTRACT(YEAR  FROM reservation_date) = p_year
    AND EXTRACT(MONTH FROM reservation_date) = p_month;

  SELECT
    COUNT(*),
    SUM(CASE WHEN EXTRACT(DOW FROM reservation_date) = 6 THEN 1 ELSE 0 END),
    SUM(CASE WHEN EXTRACT(DOW FROM reservation_date) = 0 THEN 1 ELSE 0 END)
  INTO v_w_total, v_w_sat, v_w_sun
  FROM reservations
  WHERE type = 'weekend' AND status != 'cancelled'
    AND EXTRACT(YEAR  FROM reservation_date) = p_year
    AND EXTRACT(MONTH FROM reservation_date) = p_month;

  SELECT COUNT(*) INTO v_event
  FROM reservations
  WHERE type = 'event' AND status != 'cancelled'
    AND EXTRACT(YEAR  FROM reservation_date) = p_year
    AND EXTRACT(MONTH FROM reservation_date) = p_month;

  RETURN json_build_object(
    'weekday',          COALESCE(v_weekday, 0),
    'weekend_total',    COALESCE(v_w_total, 0),
    'weekend_saturday', COALESCE(v_w_sat,   0),
    'weekend_sunday',   COALESCE(v_w_sun,   0),
    'event',            COALESCE(v_event,   0)
  );
END;
$$;

-- ──────────────────────────────────────────────
-- 5. RPC: KPI 통계
-- ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION get_kpi_stats()
RETURNS JSON
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_year         INTEGER;
  v_month        INTEGER;
  v_next_year    INTEGER;
  v_next_month   INTEGER;
  v_deducted     INTEGER;
  v_committed    INTEGER;
  v_annual_total INTEGER;
  v_limits       JSON;
  v_this         JSON;
  v_next         JSON;
  v_next_res     JSON;
BEGIN
  v_year  := EXTRACT(YEAR  FROM NOW())::INTEGER;
  v_month := EXTRACT(MONTH FROM NOW())::INTEGER;

  IF v_month = 12 THEN
    v_next_month := 1;
    v_next_year  := v_year + 1;
  ELSE
    v_next_month := v_month + 1;
    v_next_year  := v_year;
  END IF;

  -- 연간 크레딧
  SELECT
    COALESCE(SUM(CASE WHEN credit_deducted THEN credit_used ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN status IN ('confirmed','completed') THEN credit_used ELSE 0 END), 0)
  INTO v_deducted, v_committed
  FROM reservations
  WHERE EXTRACT(YEAR FROM reservation_date) = v_year
    AND status != 'cancelled';

  SELECT config_value::INTEGER INTO v_annual_total
  FROM membership_config WHERE config_key = 'annual_credit_total';

  -- 한도 설정
  SELECT json_build_object(
    'annual_total',     (SELECT config_value::INTEGER FROM membership_config WHERE config_key='annual_credit_total'),
    'weekday_monthly',  (SELECT config_value::INTEGER FROM membership_config WHERE config_key='weekday_monthly_limit'),
    'weekend_monthly',  (SELECT config_value::INTEGER FROM membership_config WHERE config_key='weekend_monthly_limit'),
    'weekend_saturday', (SELECT config_value::INTEGER FROM membership_config WHERE config_key='weekend_saturday_limit')
  ) INTO v_limits;

  v_this := _get_month_stats(v_year, v_month);
  v_next := _get_month_stats(v_next_year, v_next_month);

  -- 다음 예약
  SELECT row_to_json(t) INTO v_next_res FROM (
    SELECT r.id, r.reservation_date, r.type, r.status, e.name_ko
    FROM reservations r
    LEFT JOIN executives e ON r.executive_id = e.id
    WHERE r.reservation_date >= CURRENT_DATE
      AND r.status IN ('pending', 'confirmed')
    ORDER BY r.reservation_date ASC LIMIT 1
  ) t;

  RETURN json_build_object(
    'annual_credit', json_build_object(
      'deducted', v_deducted,
      'used',     v_committed,
      'total',    v_annual_total
    ),
    'this_month', v_this || json_build_object('year', v_year, 'month', v_month, 'limits', v_limits),
    'next_month', v_next || json_build_object('year', v_next_year, 'month', v_next_month, 'limits', v_limits),
    'next_reservation', v_next_res
  );
END;
$$;

-- ──────────────────────────────────────────────
-- 6. RPC: 임원별 사용 통계
-- ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION get_executive_stats(p_year INTEGER DEFAULT NULL)
RETURNS JSON
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_year INTEGER;
BEGIN
  v_year := COALESCE(p_year, EXTRACT(YEAR FROM NOW())::INTEGER);

  RETURN (
    SELECT json_agg(row_to_json(t))
    FROM (
      SELECT
        e.id, e.name_ko, e.name_en, e.department,
        COUNT(r.id)                                                      AS total_reservations,
        SUM(CASE WHEN r.type='weekday' THEN 1 ELSE 0 END)               AS weekday_count,
        SUM(CASE WHEN r.type='weekend' THEN 1 ELSE 0 END)               AS weekend_count,
        SUM(CASE WHEN r.type='event'   THEN 1 ELSE 0 END)               AS event_count,
        SUM(CASE WHEN r.status='confirmed' THEN r.credit_used ELSE 0 END) AS credits_used
      FROM executives e
      LEFT JOIN reservations r
        ON e.id = r.executive_id
        AND EXTRACT(YEAR FROM r.reservation_date) = v_year
      WHERE e.is_active = true
      GROUP BY e.id
      ORDER BY total_reservations DESC
    ) t
  );
END;
$$;

-- ──────────────────────────────────────────────
-- 7. RPC: 월별 예약 추이
-- ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION get_monthly_stats(p_year INTEGER DEFAULT NULL)
RETURNS JSON
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_year INTEGER;
BEGIN
  v_year := COALESCE(p_year, EXTRACT(YEAR FROM NOW())::INTEGER);

  RETURN (
    SELECT json_agg(row_to_json(t) ORDER BY (row_to_json(t)->>'month')::INTEGER)
    FROM (
      SELECT
        EXTRACT(MONTH FROM reservation_date)::INTEGER AS month,
        COUNT(*)                                       AS total,
        SUM(CASE WHEN type='weekday' THEN 1 ELSE 0 END) AS weekday,
        SUM(CASE WHEN type='weekend' THEN 1 ELSE 0 END) AS weekend
      FROM reservations
      WHERE EXTRACT(YEAR FROM reservation_date) = v_year
        AND status != 'cancelled'
      GROUP BY EXTRACT(MONTH FROM reservation_date)
      ORDER BY month
    ) t
  );
END;
$$;

-- ──────────────────────────────────────────────
-- 8. RPC: 예약 생성 (한도 검증 + 크레딧 자동 계산)
-- ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION create_reservation_safe(
  p_executive_id     INTEGER,
  p_reservation_date DATE,
  p_type             VARCHAR(20),
  p_status           VARCHAR(20) DEFAULT 'pending',
  p_notes            TEXT        DEFAULT NULL
)
RETURNS JSON
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_monthly_limit  INTEGER;
  v_saturday_limit INTEGER;
  v_monthly_count  INTEGER;
  v_saturday_count INTEGER;
  v_credit         INTEGER;
  v_dow            INTEGER;
  v_result         reservations;
BEGIN
  IF p_type = 'weekend' THEN
    SELECT config_value::INTEGER INTO v_monthly_limit  FROM membership_config WHERE config_key='weekend_monthly_limit';
    SELECT config_value::INTEGER INTO v_saturday_limit FROM membership_config WHERE config_key='weekend_saturday_limit';
    v_dow := EXTRACT(DOW FROM p_reservation_date);

    SELECT COUNT(*) INTO v_monthly_count
    FROM reservations
    WHERE type='weekend' AND status!='cancelled'
      AND EXTRACT(YEAR  FROM reservation_date) = EXTRACT(YEAR  FROM p_reservation_date)
      AND EXTRACT(MONTH FROM reservation_date) = EXTRACT(MONTH FROM p_reservation_date);

    IF v_monthly_count >= v_monthly_limit THEN
      IF v_monthly_count >= v_monthly_limit THEN
        RAISE EXCEPTION 'WEEKEND_LIMIT: 부킹한도 초과 (월 %회 한도)', v_monthly_limit;
      END IF;
    END IF;

    IF v_dow = 6 THEN
      SELECT COUNT(*) INTO v_saturday_count
      FROM reservations
      WHERE type='weekend' AND status!='cancelled'
        AND EXTRACT(DOW   FROM reservation_date) = 6
        AND EXTRACT(YEAR  FROM reservation_date) = EXTRACT(YEAR  FROM p_reservation_date)
        AND EXTRACT(MONTH FROM reservation_date) = EXTRACT(MONTH FROM p_reservation_date);

      IF v_saturday_count >= v_saturday_limit THEN
        RAISE EXCEPTION 'SATURDAY_LIMIT: 토요일 월 한도(%회)를 초과했습니다.', v_saturday_limit;
      END IF;
    END IF;
  END IF;

  -- 크레딧 계산
  SELECT config_value::INTEGER INTO v_credit
  FROM membership_config
  WHERE config_key = CASE p_type
    WHEN 'weekday' THEN 'weekday_credit'
    WHEN 'weekend' THEN 'weekend_credit'
    ELSE 'event_credit'
  END;

  INSERT INTO reservations (executive_id, reservation_date, type, status, notes, credit_used)
  VALUES (p_executive_id, p_reservation_date, p_type, COALESCE(p_status,'pending'), p_notes, COALESCE(v_credit,1))
  RETURNING * INTO v_result;

  RETURN row_to_json(v_result);
END;
$$;

-- ──────────────────────────────────────────────
-- 9. RPC: 예약 수정 (한도 검증 + 크레딧 재계산)
-- ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION update_reservation_safe(
  p_id               INTEGER,
  p_executive_id     INTEGER,
  p_reservation_date DATE,
  p_type             VARCHAR(20),
  p_status           VARCHAR(20),
  p_notes            TEXT DEFAULT NULL
)
RETURNS JSON
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_monthly_limit  INTEGER;
  v_saturday_limit INTEGER;
  v_monthly_count  INTEGER;
  v_saturday_count INTEGER;
  v_credit         INTEGER;
  v_dow            INTEGER;
  v_result         reservations;
BEGIN
  IF p_type = 'weekend' THEN
    SELECT config_value::INTEGER INTO v_monthly_limit  FROM membership_config WHERE config_key='weekend_monthly_limit';
    SELECT config_value::INTEGER INTO v_saturday_limit FROM membership_config WHERE config_key='weekend_saturday_limit';
    v_dow := EXTRACT(DOW FROM p_reservation_date);

    SELECT COUNT(*) INTO v_monthly_count
    FROM reservations
    WHERE type='weekend' AND status!='cancelled' AND id != p_id
      AND EXTRACT(YEAR  FROM reservation_date) = EXTRACT(YEAR  FROM p_reservation_date)
      AND EXTRACT(MONTH FROM reservation_date) = EXTRACT(MONTH FROM p_reservation_date);

    IF v_monthly_count >= v_monthly_limit THEN
      RAISE EXCEPTION 'WEEKEND_LIMIT: 부킹한도 초과 (월 %회 한도)', v_monthly_limit;
    END IF;

    IF v_dow = 6 THEN
      SELECT COUNT(*) INTO v_saturday_count
      FROM reservations
      WHERE type='weekend' AND status!='cancelled' AND id != p_id
        AND EXTRACT(DOW   FROM reservation_date) = 6
        AND EXTRACT(YEAR  FROM reservation_date) = EXTRACT(YEAR  FROM p_reservation_date)
        AND EXTRACT(MONTH FROM reservation_date) = EXTRACT(MONTH FROM p_reservation_date);

      IF v_saturday_count >= v_saturday_limit THEN
        RAISE EXCEPTION 'SATURDAY_LIMIT: 토요일 월 한도(%회)를 초과했습니다.', v_saturday_limit;
      END IF;
    END IF;
  END IF;

  SELECT config_value::INTEGER INTO v_credit
  FROM membership_config
  WHERE config_key = CASE p_type
    WHEN 'weekday' THEN 'weekday_credit'
    WHEN 'weekend' THEN 'weekend_credit'
    ELSE 'event_credit'
  END;

  UPDATE reservations
  SET executive_id=p_executive_id, reservation_date=p_reservation_date,
      type=p_type, status=p_status, notes=p_notes, credit_used=COALESCE(v_credit,1)
  WHERE id = p_id
  RETURNING * INTO v_result;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'NOT_FOUND: 예약을 찾을 수 없습니다.';
  END IF;

  RETURN row_to_json(v_result);
END;
$$;

-- ──────────────────────────────────────────────
-- 10. 스케줄러 함수 (pg_cron에서 호출)
-- ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION run_daily_jobs()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER AS $$
BEGIN
  -- 규칙 1: 자동 확정 (21일 이내 pending → confirmed)
  UPDATE reservations
  SET status = 'confirmed', auto_confirmed = true
  WHERE status = 'pending'
    AND reservation_date <= CURRENT_DATE + INTERVAL '21 days'
    AND reservation_date >= CURRENT_DATE;

  -- 규칙 2: 크레딧 차감 (지난 confirmed → completed + credit_log)
  WITH deducted AS (
    UPDATE reservations
    SET credit_deducted = true, status = 'completed'
    WHERE status = 'confirmed'
      AND reservation_date < CURRENT_DATE
      AND credit_deducted = false
    RETURNING id, executive_id, credit_used, reservation_date
  )
  INSERT INTO credit_log (reservation_id, executive_id, credits, reason)
  SELECT id, executive_id, credit_used,
         '예약 완료 자동 차감 (' || reservation_date::TEXT || ')'
  FROM deducted;
END;
$$;

-- ──────────────────────────────────────────────
-- 11. pg_cron 스케줄 등록 (매일 00:00 KST = 15:00 UTC)
--     Supabase Dashboard > Database > pg_cron 에서도 설정 가능
-- ──────────────────────────────────────────────
SELECT cron.schedule(
  'dagolf-daily-jobs',
  '0 15 * * *',
  $$SELECT run_daily_jobs()$$
);

-- ──────────────────────────────────────────────
-- 12. 샘플 데이터
-- ──────────────────────────────────────────────
INSERT INTO executives (name_ko, name_en, department) VALUES
  ('김철수', 'Kim Chul-su',    '전략기획팀'),
  ('이영희', 'Lee Young-hee',  '영업본부'),
  ('박지성', 'Park Ji-sung',   '경영지원팀'),
  ('최민준', 'Choi Min-jun',   'IR팀')
ON CONFLICT DO NOTHING;

INSERT INTO reservations (executive_id, reservation_date, type, status) VALUES
  (1, CURRENT_DATE + 2,  'weekday', 'confirmed'),
  (2, CURRENT_DATE + 8,  'weekend', 'pending'),
  (3, CURRENT_DATE + 15, 'event',   'confirmed'),
  (4, CURRENT_DATE + 5,  'weekday', 'confirmed'),
  (1, CURRENT_DATE + 22, 'weekend', 'confirmed')
ON CONFLICT DO NOTHING;

INSERT INTO events (name, event_date, description) VALUES
  ('Annual Charity Open',   CURRENT_DATE + 30, '연간 자선 골프 대회'),
  ('Executive Tournament',  CURRENT_DATE + 45, '임원진 친선 대회'),
  ('VIP Member Day',        CURRENT_DATE + 60, 'VIP 회원 특별 행사')
ON CONFLICT DO NOTHING;
