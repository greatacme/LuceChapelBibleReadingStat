-- 기간 카드: 플랜 최초 날짜 ~ LEAST(최종 완료 기록일, 플랜 최종 날짜).
-- 그 외 통계: 플랜 최초 날짜 ~ 최종 완료 기록일(양 끝 포함).
-- ============================================================
-- Luce Chapel Bible Reading 종합 통계 RPC 함수 (ver.1.11.261210.1605)
-- ============================================================
-- 변경 사항:
-- 1. [추가] groups.use_yn = 'Y' 및 users.use_yn = 'Y' 조건 추가 (사용여부 Y인 그룹·사용자만 전체 통계에 반영)
-- 2. [유지] 일자별 참여 인원수 TOP 5 / BOTTOM 5 (top_user_days, bottom_user_days) 유지 (일괄 등록 세션 제외, pattern_records 기준)
-- 3. [유지] 일자별 추이(daily_trend)의 일별 순 참여 인원수(users) 필드 유지
-- 4. [유지] 비하인드 통계(behind_stats) 공동체 동시 통독 하이라이트 2종 유지:
--    - 가장 뜨거운 1시간 TOP 5 (hottest_hours): KST 일자·시간대(1시간 단위) 동시 참여 인원수 기준
--    - 월별 최고 동참일 (monthly_peak_attendance_days): 각 달의 순 참여 인원수 1위
-- 5. [유지] 일괄 등록 제외 기준: 연속 등록 세션 기준(B 단순안)
--    - 직전 완료 기록과 60초 이내로 이어진 연속 등록 세션 중 25장 이상 · 분당 2장 이상인 세션만 제외
--    - 월별·일자별·TOP 5·요일별·시간대별·비하인드(새벽/심야/집중/가장 뜨거운 1시간/월별 최고 동참일) 모두 pattern_records 기준 통일
--    - 같은 날 다른 시간대의 정상 등록 및 개요/조별/개인 진도율은 원본 기록 유지
-- 6. 비하인드 통계(behind_stats) 기존 항목 TOP 5 유지:
--    - 새벽 통독왕 (dawn_readers): KST 03~06시(03:00~05:59) 읽은 장수 기준 (일괄 등록 세션 제외)
--    - 심야 통독왕 (late_night_readers): KST 23~03시(23:00~02:59) 읽은 장수 기준 (일괄 등록 세션 제외)
--    - 집중 통독왕 (intensive_readers): 하루 최다 집중 통독 1인 최고 일일 장수 기준 (일괄 등록 세션 제외)
--    - 꾸준함의 달인 (consistent_readers): 전체 성도 대상, 소속 플랜 전체 일자 대비 출석률 기준
--    - 그룹 결속력 세부항목별 (group_cohesion_details): 동반출석률(플랜 전체 일자 기준) / 진도 균형도 / 함께 읽은 날(개인 제외) 각각 TOP 5 (가중치·참여율 제외)
-- 7. 전체 통계에서 "제2청장년회" 제외
-- 8. 완독 달성일(finished_at) 고정일자 산출 및 조별 완독률 유지
-- 9. 순수 읽기 전용(STABLE) CTE 방식 유지 (테이블 변경/삭제 일체 없음)
-- 10. 버전 표기 체계: ver.major.minor.yymmdd.hh24mi
-- ============================================================

CREATE OR REPLACE FUNCTION public.get_bible_reading_stats(
  p_ministry_cd TEXT DEFAULT '0',
  -- 기존 호출 호환용 인자. 날짜 필터는 적용하지 않음.
  p_base_date   DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
SET statement_timeout = '15s'
SET work_mem = '32MB'
AS $$
DECLARE
  v_result JSONB;
BEGIN
  WITH
  -- 1. 대상 시즌 기본 정보
  ministry_info AS (
    SELECT COALESCE(code_nm, '2026 연세대학교회 성경통독') AS ministry_nm,
           COALESCE(description, '연세대학교회') AS ministry_desc
    FROM public."COMM_CODE"
    WHERE code_group = 'ministry' AND code_cd = p_ministry_cd
    UNION ALL
    SELECT '2026 연세대학교회 성경통독', '연세대학교회'
    LIMIT 1
  ),
  -- 2. 해당 시즌 소속 그룹 ("제2청장년회" 제외, 사용여부 Y만 포함)
  tgt_groups AS MATERIALIZED (
    SELECT g.group_code,
           COALESCE(g.group_nm, g.group_code) AS group_nm,
           COALESCE(g.plan_set_cd, '1') AS plan_set_cd
    FROM public.groups g
    WHERE g.ministry_cd = p_ministry_cd
      AND UPPER(TRIM(COALESCE(g.use_yn, ''))) = 'Y'
      AND TRIM(COALESCE(g.group_nm, '')) <> '제2청장년회'
      AND TRIM(COALESCE(g.group_code, '')) <> '제2청장년회'
  ),
  -- 3. 대상 사용자 (사용여부 Y만 포함)
  tgt_users AS MATERIALIZED (
    SELECT u.id, u.nickname, u.group_code, tg.group_nm, tg.plan_set_cd
    FROM public.users u
    JOIN tgt_groups tg ON u.group_code = tg.group_code
    WHERE UPPER(TRIM(COALESCE(u.use_yn, ''))) = 'Y'
  ),
  -- 4. 대상 플랜 및 구약/신약 구분
  tgt_plans AS MATERIALIZED (
    SELECT pl.id, pl.date, pl.book, pl.chapter_no, pl.plan_set_cd,
           COALESCE(b.testament, 'OT') AS testament
    FROM public.plans pl
    JOIN (SELECT DISTINCT plan_set_cd FROM tgt_groups) g ON pl.plan_set_cd = g.plan_set_cd
    LEFT JOIN public.book b ON b.name_ko = pl.book
  ),
  -- 5. 해당 시즌의 전체 완료 기록 (날짜 제한 없음, KST 변환 1회 계산)
  tgt_records AS MATERIALIZED (
    SELECT r.id,
           r.user_id,
           r.plan_id,
           r.updated_at,
           kst.ts::DATE AS read_date,
           TO_CHAR(kst.ts, 'YYYY-MM') AS read_month,
           EXTRACT(DOW FROM kst.ts)::INT AS dow_num,
           EXTRACT(HOUR FROM kst.ts)::INT AS hour_num,
           u.nickname,
           u.group_code,
           u.group_nm,
           tp.testament
    FROM public.records r
    JOIN tgt_users u ON r.user_id = u.id
    JOIN tgt_plans tp ON r.plan_id = tp.id
    CROSS JOIN LATERAL (SELECT (r.updated_at AT TIME ZONE 'Asia/Seoul') AS ts) kst
    WHERE r.completed = true
  ),
  -- 일괄 등록 세션(직전 완료와 60초 이내로 이어진 연속 등록 묶음 중
  -- 25장 이상 & 분당 2장 이상)의 기록만 패턴/월별 통계에서 제외.
  -- 같은 정렬 키(user_id, updated_at, id)에서 total_seq도 함께 계산.
  record_gaps AS (
    SELECT r.*,
           EXTRACT(EPOCH FROM (
             r.updated_at - LAG(r.updated_at) OVER (
               PARTITION BY r.user_id
               ORDER BY r.updated_at ASC, r.id ASC
             )
           )) AS gap_sec,
           ROW_NUMBER() OVER (
             PARTITION BY r.user_id
             ORDER BY r.updated_at ASC, r.id ASC
           ) AS total_seq
    FROM tgt_records r
  ),
  record_sessions AS MATERIALIZED (
    SELECT rg.*,
           SUM(CASE WHEN rg.gap_sec IS NULL OR rg.gap_sec > 60 THEN 1 ELSE 0 END) OVER (
             PARTITION BY rg.user_id
             ORDER BY rg.updated_at ASC, rg.id ASC
           ) AS session_id
    FROM record_gaps rg
  ),
  session_stats AS (
    SELECT user_id,
           session_id,
           COUNT(*) AS chapters,
           EXTRACT(EPOCH FROM (MAX(updated_at) - MIN(updated_at))) AS span_sec
    FROM record_sessions
    GROUP BY user_id, session_id
  ),
  pattern_records AS MATERIALIZED (
    SELECT rs.id,
           rs.user_id,
           rs.updated_at,
           rs.read_date,
           rs.read_month,
           rs.hour_num,
           rs.nickname,
           rs.group_nm
    FROM record_sessions rs
    JOIN session_stats ss
      ON ss.user_id = rs.user_id
     AND ss.session_id = rs.session_id
    WHERE NOT (
      ss.chapters >= 25
      AND (ss.span_sec <= 0 OR ss.chapters / (ss.span_sec / 60.0) >= 2.0)
    )
  ),
  -- 6. 사용자별 구약/신약 장별 완료 순번 부여 (정확한 완독 달성일 계산용)
  ranked_records AS (
    SELECT r.user_id,
           r.testament,
           r.read_date,
           r.total_seq,
           ROW_NUMBER() OVER (
             PARTITION BY r.user_id, r.testament
             ORDER BY r.updated_at ASC, r.id ASC
           ) AS testament_seq
    FROM record_sessions r
  ),
  -- 7. 사용자별 정확한 완독 달성 일자
  user_finish_dates AS (
    SELECT user_id,
           -- 구약 929번째 완료 일자
           COALESCE(
             MAX(read_date) FILTER (WHERE testament = 'OT' AND testament_seq = 929),
             MAX(read_date) FILTER (WHERE testament = 'OT')
           ) AS ot_finished_at,
           -- 신약 260번째 완료 일자
           COALESCE(
             MAX(read_date) FILTER (WHERE testament = 'NT' AND testament_seq = 260),
             MAX(read_date) FILTER (WHERE testament = 'NT')
           ) AS nt_finished_at,
           -- 전체 1,189번째 완료 일자
           COALESCE(
             MAX(read_date) FILTER (WHERE total_seq = 1189),
             MAX(read_date)
           ) AS all_finished_at
    FROM ranked_records
    GROUP BY user_id
  ),
  -- 8. 시작일은 시즌 내 모든 그룹이 연결한 플랜의 가장 이른 날짜.
  -- 사용자/기록이 없는 그룹의 플랜도 포함하며, 다른 시즌의 플랜은 제외.
  plan_range AS (
    SELECT MIN(date)::DATE AS start_date,
           MAX(date)::DATE AS end_date
    FROM tgt_plans
  ),
  record_range AS (
    SELECT (SELECT start_date FROM plan_range) AS start_date,
           MAX(read_date) AS end_date
    FROM tgt_records
  ),
  -- 카드만 플랜 종료일로 제한. 기록이 없으면 종료일도 없음.
  card_range AS (
    SELECT rr.start_date,
           CASE WHEN rr.end_date IS NOT NULL
                THEN LEAST(rr.end_date, pr.end_date)
           END AS end_date
    FROM record_range rr
    CROSS JOIN plan_range pr
  ),
  -- 9. 사용자별 누적 완독 현황 (tgt_records 선집계 후 조인)
  user_record_counts AS (
    SELECT user_id,
           COUNT(*) FILTER (WHERE testament = 'OT') AS ot_count,
           COUNT(*) FILTER (WHERE testament = 'NT') AS nt_count,
           COUNT(*) AS total_count
    FROM tgt_records
    GROUP BY user_id
  ),
  user_progress AS MATERIALIZED (
    SELECT u.id AS user_id,
           u.nickname,
           u.group_code,
           u.group_nm,
           COALESCE(urc.ot_count, 0) AS ot_count,
           COALESCE(urc.nt_count, 0) AS nt_count,
           COALESCE(urc.total_count, 0) AS total_count,
           CASE WHEN COALESCE(urc.ot_count, 0) >= 929 THEN ufd.ot_finished_at END AS ot_finished_at,
           CASE WHEN COALESCE(urc.nt_count, 0) >= 260 THEN ufd.nt_finished_at END AS nt_finished_at,
           CASE WHEN COALESCE(urc.total_count, 0) >= 1189 THEN ufd.all_finished_at END AS all_finished_at
    FROM tgt_users u
    LEFT JOIN user_record_counts urc ON urc.user_id = u.id
    LEFT JOIN user_finish_dates ufd ON ufd.user_id = u.id
  ),
  -- 10. 개요 요약 (user_progress 단일 집계)
  overview_agg AS (
    SELECT COUNT(*)::BIGINT AS total_users,
           COUNT(*) FILTER (WHERE total_count > 0)::BIGINT AS active_users,
           COALESCE(SUM(total_count), 0)::BIGINT AS total_read_chapters,
           COUNT(*) FILTER (WHERE ot_count >= 929)::BIGINT AS ot_finishers_cnt,
           COUNT(*) FILTER (WHERE nt_count >= 260)::BIGINT AS nt_finishers_cnt,
           COUNT(*) FILTER (WHERE (ot_count >= 929 AND nt_count >= 260) OR total_count >= 1189)::BIGINT AS all_finishers_cnt
    FROM user_progress
  ),
  overview_data AS (
    SELECT
      cr.start_date::TEXT AS start_date,
      cr.end_date::TEXT AS end_date,
      GREATEST(0, COALESCE(cr.end_date - cr.start_date + 1, 0)) AS elapsed_days,
      oa.total_users,
      oa.active_users,
      oa.total_read_chapters,
      CASE WHEN oa.total_users > 0 AND (rr.end_date - rr.start_date + 1) > 0
           THEN ROUND(oa.total_read_chapters::NUMERIC / GREATEST(1, (rr.end_date - rr.start_date + 1)) / oa.total_users, 2)
           ELSE 0
      END AS daily_avg_per_user,
      oa.ot_finishers_cnt,
      CASE WHEN oa.total_users > 0
           THEN ROUND(oa.ot_finishers_cnt::NUMERIC / oa.total_users * 100, 1)
           ELSE 0
      END AS ot_rate,
      oa.nt_finishers_cnt,
      CASE WHEN oa.total_users > 0
           THEN ROUND(oa.nt_finishers_cnt::NUMERIC / oa.total_users * 100, 1)
           ELSE 0
      END AS nt_rate,
      oa.all_finishers_cnt,
      CASE WHEN oa.total_users > 0
           THEN ROUND(oa.all_finishers_cnt::NUMERIC / oa.total_users * 100, 1)
           ELSE 0
      END AS all_rate
    FROM record_range rr
    CROSS JOIN card_range cr
    CROSS JOIN overview_agg oa
  ),
  -- 기간 전체를 달력으로 생성하여 무기록일도 0장으로 포함.
  calendar_days AS (
    SELECT day::DATE AS read_date
    FROM record_range rr
    CROSS JOIN LATERAL generate_series(rr.start_date::TIMESTAMP, rr.end_date::TIMESTAMP, INTERVAL '1 day') AS day
  ),
  daily_pattern_agg AS MATERIALIZED (
    SELECT read_date,
           TO_CHAR(read_date, 'YYYY-MM') AS read_month,
           COUNT(*)::BIGINT AS chapters,
           COUNT(DISTINCT user_id)::INT AS users
    FROM pattern_records
    GROUP BY read_date
  ),
  daily_counts AS MATERIALIZED (
    SELECT c.read_date,
           COALESCE(dpa.chapters, 0)::BIGINT AS chapters,
           COALESCE(dpa.users, 0)::INT AS users
    FROM calendar_days c
    LEFT JOIN daily_pattern_agg dpa ON dpa.read_date = c.read_date
  ),
  daily_trend AS (
    SELECT COALESCE(JSONB_AGG(jsonb_build_object('date', read_date::TEXT, 'chapters', chapters, 'users', users) ORDER BY read_date), '[]'::JSONB) AS json_val
    FROM daily_counts
  ),
  top_days AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (ORDER BY chapters DESC, read_date DESC) AS rank,
             read_date::TEXT AS date, chapters,
             (ARRAY['일','월','화','수','목','금','토'])[EXTRACT(DOW FROM read_date)::INT + 1] AS dow
      FROM daily_counts ORDER BY chapters DESC, read_date DESC LIMIT 5
    ) sub
  ),
  bottom_days AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (ORDER BY chapters ASC, read_date ASC) AS rank,
             read_date::TEXT AS date, chapters,
             (ARRAY['일','월','화','수','목','금','토'])[EXTRACT(DOW FROM read_date)::INT + 1] AS dow
      FROM daily_counts ORDER BY chapters ASC, read_date ASC LIMIT 5
    ) sub
  ),
  top_user_days AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (ORDER BY users DESC, chapters DESC, read_date DESC) AS rank,
             read_date::TEXT AS date,
             users,
             chapters,
             CASE WHEN (SELECT COUNT(*) FROM tgt_users) > 0
                  THEN ROUND(users::NUMERIC / (SELECT COUNT(*) FROM tgt_users) * 100, 1)
                  ELSE 0
             END AS participation_rate,
             (ARRAY['일','월','화','수','목','금','토'])[EXTRACT(DOW FROM read_date)::INT + 1] AS dow
      FROM daily_counts
      ORDER BY users DESC, chapters DESC, read_date DESC
      LIMIT 5
    ) sub
  ),
  bottom_user_days AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (ORDER BY users ASC, chapters ASC, read_date ASC) AS rank,
             read_date::TEXT AS date,
             users,
             chapters,
             CASE WHEN (SELECT COUNT(*) FROM tgt_users) > 0
                  THEN ROUND(users::NUMERIC / (SELECT COUNT(*) FROM tgt_users) * 100, 1)
                  ELSE 0
             END AS participation_rate,
             (ARRAY['일','월','화','수','목','금','토'])[EXTRACT(DOW FROM read_date)::INT + 1] AS dow
      FROM daily_counts
      ORDER BY users ASC, chapters ASC, read_date ASC
      LIMIT 5
    ) sub
  ),
  -- 14. 월별 차트 (일괄 등록 세션 제외, daily_pattern_agg 재사용)
  monthly_data AS (
    SELECT COALESCE(JSONB_AGG(sub), '[]'::JSONB) AS json_val
    FROM (
      SELECT read_month AS month, SUM(chapters)::BIGINT AS chapters
      FROM daily_pattern_agg
      GROUP BY read_month
      ORDER BY read_month ASC
    ) sub
  ),
  -- 요일별 하루 평균: 제외 후 장수 / 기간 내 해당 요일 날짜 수 (0장 포함).
  dow_data AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY num), '[]'::JSONB) AS json_val
    FROM (
      SELECT d.num, d.name AS day,
             COALESCE(SUM(c.chapters), 0) AS chapters,
             COUNT(c.read_date) AS day_count,
             COALESCE(ROUND(AVG(c.chapters), 1), 0) AS avg_chapters
      FROM (VALUES (0,'일'),(1,'월'),(2,'화'),(3,'수'),(4,'목'),(5,'금'),(6,'토')) AS d(num,name)
      LEFT JOIN daily_counts c ON EXTRACT(DOW FROM c.read_date)::INT = d.num
      GROUP BY d.num, d.name
    ) sub
  ),
  -- 16. 시간대별 차트 (0시~23시, 일괄 등록 세션 제외)
  hourly_data AS (
    SELECT COALESCE(JSONB_AGG(sub), '[]'::JSONB) AS json_val
    FROM (
      WITH hours AS (
        SELECT generate_series(0, 23) AS h
      ),
      hourly_agg AS (
        SELECT hour_num, COUNT(*)::BIGINT AS chapters
        FROM pattern_records
        GROUP BY hour_num
      )
      SELECT h.h AS hour,
             TO_CHAR(h.h, 'FM00') || '시' AS hour_label,
             COALESCE(ha.chapters, 0)::BIGINT AS chapters
      FROM hours h
      LEFT JOIN hourly_agg ha ON ha.hour_num = h.h
      ORDER BY h.h ASC
    ) sub
  ),
  -- 17~18. 조별 현황 (user_progress 기반 단일 집계: 총 장수 + 1인당 평균 + 완독률)
  groups_data AS (
    SELECT COALESCE(JSONB_AGG(sub), '[]'::JSONB) AS json_val
    FROM (
      SELECT g.group_code,
             g.group_nm,
             COUNT(up.user_id)::BIGINT AS user_count,
             COALESCE(SUM(up.total_count), 0)::BIGINT AS total_chapters,
             ROUND(COALESCE(SUM(up.total_count), 0)::NUMERIC / NULLIF(COUNT(up.user_id), 0), 1) AS avg_per_user,
             COUNT(up.user_id) FILTER (WHERE (up.ot_count >= 929 AND up.nt_count >= 260) OR up.total_count >= 1189)::BIGINT AS all_finishers_cnt,
             ROUND(COUNT(up.user_id) FILTER (WHERE (up.ot_count >= 929 AND up.nt_count >= 260) OR up.total_count >= 1189)::NUMERIC / NULLIF(COUNT(up.user_id), 0) * 100, 1) AS all_rate,
             COUNT(up.user_id) FILTER (WHERE up.ot_count >= 929)::BIGINT AS ot_finishers_cnt,
             ROUND(COUNT(up.user_id) FILTER (WHERE up.ot_count >= 929)::NUMERIC / NULLIF(COUNT(up.user_id), 0) * 100, 1) AS ot_rate,
             COUNT(up.user_id) FILTER (WHERE up.nt_count >= 260)::BIGINT AS nt_finishers_cnt,
             ROUND(COUNT(up.user_id) FILTER (WHERE up.nt_count >= 260)::NUMERIC / NULLIF(COUNT(up.user_id), 0) * 100, 1) AS nt_rate
      FROM tgt_groups g
      LEFT JOIN user_progress up ON up.group_code = g.group_code
      GROUP BY g.group_code, g.group_nm
      ORDER BY total_chapters DESC, g.group_nm ASC
    ) sub
  ),
  -- 19. 완독자 목록 (정확한 완독 달성일 기준 정렬)
  finishers_all AS (
    SELECT COALESCE(JSONB_AGG(sub), '[]'::JSONB) AS json_val
    FROM (
      SELECT nickname, group_nm, total_count AS chapters, all_finished_at::TEXT AS finished_at
      FROM user_progress
      WHERE (ot_count >= 929 AND nt_count >= 260) OR total_count >= 1189
      ORDER BY all_finished_at ASC, nickname ASC
    ) sub
  ),
  finishers_ot AS (
    SELECT COALESCE(JSONB_AGG(sub), '[]'::JSONB) AS json_val
    FROM (
      SELECT nickname, group_nm, ot_count AS chapters, ot_finished_at::TEXT AS finished_at
      FROM user_progress
      WHERE ot_count >= 929
      ORDER BY ot_finished_at ASC, nickname ASC
    ) sub
  ),
  finishers_nt AS (
    SELECT COALESCE(JSONB_AGG(sub), '[]'::JSONB) AS json_val
    FROM (
      SELECT nickname, group_nm, nt_count AS chapters, nt_finished_at::TEXT AS finished_at
      FROM user_progress
      WHERE nt_count >= 260
      ORDER BY nt_finished_at ASC, nickname ASC
    ) sub
  ),
  -- 20. 비하인드 통계 1: 새벽시간(KST 03:00~05:59) 최다 통독 성도 TOP 5 (일괄 등록 세션 제외)
  user_pattern_totals AS (
    SELECT user_id, COUNT(*)::BIGINT AS pattern_chapters
    FROM pattern_records
    GROUP BY user_id
  ),
  behind_dawn_readers AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (
               ORDER BY COUNT(*) DESC, COUNT(DISTINCT r.read_date) DESC, r.nickname ASC, r.user_id ASC
             ) AS rank,
             r.user_id,
             r.nickname,
             r.group_nm,
             COUNT(*)::BIGINT AS chapters,
             COUNT(DISTINCT r.read_date)::INT AS dawn_days,
             COALESCE(ROUND(COUNT(*)::NUMERIC / NULLIF(upt.pattern_chapters, 0) * 100, 1), 0) AS dawn_ratio
      FROM pattern_records r
      LEFT JOIN user_pattern_totals upt ON upt.user_id = r.user_id
      WHERE r.hour_num BETWEEN 3 AND 5
      GROUP BY r.user_id, r.nickname, r.group_nm, upt.pattern_chapters
      HAVING COUNT(*) > 0
      ORDER BY COUNT(*) DESC, COUNT(DISTINCT r.read_date) DESC, r.nickname ASC, r.user_id ASC
      LIMIT 5
    ) sub
  ),
  -- 20-2. 비하인드 통계 1-2: 심야시간(KST 23:00~02:59) 최다 통독 성도 TOP 5 (일괄 등록 세션 제외)
  behind_late_night_readers AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (
               ORDER BY COUNT(*) DESC, COUNT(DISTINCT r.read_date) DESC, r.nickname ASC, r.user_id ASC
             ) AS rank,
             r.user_id,
             r.nickname,
             r.group_nm,
             COUNT(*)::BIGINT AS chapters,
             COUNT(DISTINCT r.read_date)::INT AS night_days,
             COALESCE(ROUND(COUNT(*)::NUMERIC / NULLIF(upt.pattern_chapters, 0) * 100, 1), 0) AS night_ratio
      FROM pattern_records r
      LEFT JOIN user_pattern_totals upt ON upt.user_id = r.user_id
      WHERE r.hour_num IN (23, 0, 1, 2)
      GROUP BY r.user_id, r.nickname, r.group_nm, upt.pattern_chapters
      HAVING COUNT(*) > 0
      ORDER BY COUNT(*) DESC, COUNT(DISTINCT r.read_date) DESC, r.nickname ASC, r.user_id ASC
      LIMIT 5
    ) sub
  ),
  -- 20-3. 비하인드 통계 1-3: 하루 최다 집중 통독 성도 TOP 5 (1인 1최고기록, 일괄 등록 세션 제외)
  user_pattern_daily AS (
    SELECT r.user_id,
           r.nickname,
           r.group_nm,
           r.read_date,
           COUNT(*)::BIGINT AS chapters,
           ROUND(EXTRACT(EPOCH FROM (MAX(r.updated_at) - MIN(r.updated_at))) / 60.0)::INT AS span_minutes
    FROM pattern_records r
    GROUP BY r.user_id, r.nickname, r.group_nm, r.read_date
  ),
  user_best_reading_day AS (
    SELECT user_id,
           nickname,
           group_nm,
           read_date AS best_date,
           chapters,
           span_minutes,
           ROW_NUMBER() OVER (
             PARTITION BY user_id
             ORDER BY chapters DESC, span_minutes DESC, read_date ASC
           ) AS rn
    FROM user_pattern_daily
  ),
  behind_intensive_readers AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (
               ORDER BY ub.chapters DESC, COALESCE(up.total_count, 0) DESC, ub.best_date ASC, ub.nickname ASC, ub.user_id ASC
             ) AS rank,
             ub.user_id,
             ub.nickname,
             ub.group_nm,
             ub.chapters,
             ub.best_date::TEXT AS best_date,
             ub.span_minutes,
             COALESCE(up.total_count, 0)::BIGINT AS total_chapters
      FROM user_best_reading_day ub
      LEFT JOIN user_progress up ON up.user_id = ub.user_id
      WHERE ub.rn = 1 AND ub.chapters > 0
      ORDER BY ub.chapters DESC, COALESCE(up.total_count, 0) DESC, ub.best_date ASC, ub.nickname ASC, ub.user_id ASC
      LIMIT 5
    ) sub
  ),
  -- 21. 비하인드 통계 2: 꾸준하게 읽은 성도 TOP 5 (전체 성도 대상, 소속 플랜 전체 일자 대비 출석률 기준)
  plan_set_total_days AS (
    SELECT plan_set_cd, COUNT(DISTINCT date::DATE)::INT AS plan_days
    FROM tgt_plans
    WHERE date IS NOT NULL
    GROUP BY plan_set_cd
  ),
  user_reading_dates AS (
    SELECT DISTINCT user_id, read_date
    FROM tgt_records
  ),
  user_consistency_base AS (
    SELECT up.user_id,
           up.nickname,
           up.group_code,
           up.group_nm,
           up.total_count::BIGINT AS total_chapters,
           COUNT(urd.read_date)::INT AS reading_days,
           COALESCE(ptd.plan_days, 0)::INT AS plan_days,
           CASE
             WHEN COALESCE(ptd.plan_days, 0) > 0
             THEN LEAST(100.0, ROUND(COUNT(urd.read_date)::NUMERIC / ptd.plan_days * 100, 1))
             ELSE 0
           END AS consistency_rate
    FROM user_progress up
    JOIN tgt_groups tg ON tg.group_code = up.group_code
    LEFT JOIN plan_set_total_days ptd ON ptd.plan_set_cd = tg.plan_set_cd
    LEFT JOIN user_reading_dates urd ON urd.user_id = up.user_id
    GROUP BY up.user_id, up.nickname, up.group_code, up.group_nm, up.total_count, ptd.plan_days
  ),
  behind_consistent_readers AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (
               ORDER BY consistency_rate DESC, reading_days DESC, total_chapters DESC, nickname ASC, user_id ASC
             ) AS rank,
             user_id,
             nickname,
             group_nm,
             consistency_rate,
             reading_days,
             plan_days,
             total_chapters
      FROM user_consistency_base
      WHERE reading_days > 0
      ORDER BY consistency_rate DESC, reading_days DESC, total_chapters DESC, nickname ASC, user_id ASC
      LIMIT 5
    ) sub
  ),
  -- 22. 비하인드 통계 3: 그룹 결속력 세부항목별 TOP 5 그룹 (2인 이상 & 활동 기록 있는 그룹, 가중치 없음)
  group_co_read_days AS (
    SELECT group_code, COUNT(*)::INT AS co_read_days
    FROM (
      SELECT group_code, read_date
      FROM tgt_records
      GROUP BY group_code, read_date
      HAVING COUNT(DISTINCT user_id) >= 2
    ) gd
    GROUP BY group_code
  ),
  group_cohesion_metrics AS (
    SELECT g.group_code,
           g.group_nm,
           COUNT(ucb.user_id)::INT AS user_count,
           COUNT(ucb.user_id) FILTER (WHERE ucb.total_chapters > 0)::INT AS active_users,
           COALESCE(ROUND(COUNT(ucb.user_id) FILTER (WHERE ucb.total_chapters > 0)::NUMERIC / NULLIF(COUNT(ucb.user_id), 0) * 100, 1), 0) AS active_rate,
           CASE WHEN COALESCE(ptd.plan_days, 0) > 0 AND COUNT(ucb.user_id) > 0
                THEN LEAST(100.0, ROUND(COALESCE(SUM(ucb.reading_days), 0)::NUMERIC / NULLIF(COUNT(ucb.user_id) * ptd.plan_days, 0) * 100, 1))
                ELSE 0
           END AS daily_sync_rate,
           CASE WHEN COALESCE(AVG(ucb.total_chapters), 0) > 0
                THEN ROUND(GREATEST(0, 1 - COALESCE(STDDEV_POP(ucb.total_chapters), 0) / NULLIF(AVG(ucb.total_chapters), 0)) * 100, 1)
                ELSE 0
           END AS evenness_rate,
           COALESCE(gcr.co_read_days, 0)::INT AS co_read_days
    FROM tgt_groups g
    LEFT JOIN plan_set_total_days ptd ON ptd.plan_set_cd = g.plan_set_cd
    LEFT JOIN user_consistency_base ucb ON ucb.group_code = g.group_code
    LEFT JOIN group_co_read_days gcr ON gcr.group_code = g.group_code
    GROUP BY g.group_code, g.group_nm, gcr.co_read_days, ptd.plan_days
    HAVING COUNT(ucb.user_id) >= 2 AND COALESCE(SUM(ucb.total_chapters), 0) > 0
  ),
  behind_cohesion_daily_sync AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (
               ORDER BY daily_sync_rate DESC, co_read_days DESC, active_rate DESC, user_count DESC, group_nm ASC
             ) AS rank,
             group_code,
             group_nm,
             user_count,
             active_users,
             active_rate,
             daily_sync_rate,
             evenness_rate,
             co_read_days
      FROM group_cohesion_metrics
      ORDER BY daily_sync_rate DESC, co_read_days DESC, active_rate DESC, user_count DESC, group_nm ASC
      LIMIT 5
    ) sub
  ),
  behind_cohesion_evenness AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (
               ORDER BY evenness_rate DESC, active_rate DESC, daily_sync_rate DESC, user_count DESC, group_nm ASC
             ) AS rank,
             group_code,
             group_nm,
             user_count,
             active_users,
             active_rate,
             daily_sync_rate,
             evenness_rate,
             co_read_days
      FROM group_cohesion_metrics
      ORDER BY evenness_rate DESC, active_rate DESC, daily_sync_rate DESC, user_count DESC, group_nm ASC
      LIMIT 5
    ) sub
  ),
  behind_cohesion_co_read_days AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (
               ORDER BY co_read_days DESC, daily_sync_rate DESC, active_users DESC, user_count DESC, group_nm ASC
             ) AS rank,
             group_code,
             group_nm,
             user_count,
             active_users,
             active_rate,
             daily_sync_rate,
             evenness_rate,
             co_read_days
      FROM group_cohesion_metrics
      WHERE co_read_days > 0
        AND TRIM(group_nm) <> '개인'
        AND TRIM(group_code) <> '개인'
      ORDER BY co_read_days DESC, daily_sync_rate DESC, active_users DESC, user_count DESC, group_nm ASC
      LIMIT 5
    ) sub
  ),
  -- 23. 비하인드 통계 4: 가장 뜨거운 1시간 TOP 5 (특정 날짜·1시간 단위 동시 통독 인원, 일괄 등록 세션 제외)
  behind_hottest_hours AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY rank), '[]'::JSONB) AS json_val
    FROM (
      SELECT ROW_NUMBER() OVER (
               ORDER BY COUNT(DISTINCT r.user_id) DESC, COUNT(*) DESC, r.read_date DESC, r.hour_num ASC
             ) AS rank,
             r.read_date::TEXT AS date,
             (ARRAY['일','월','화','수','목','금','토'])[EXTRACT(DOW FROM r.read_date)::INT + 1] AS dow,
             r.hour_num::INT AS hour,
             TO_CHAR(r.hour_num, 'FM00') || ':00~' || TO_CHAR(r.hour_num, 'FM00') || ':59' AS hour_label,
             COUNT(DISTINCT r.user_id)::INT AS user_count,
             (SELECT COUNT(*)::INT FROM tgt_users) AS total_users,
             CASE WHEN (SELECT COUNT(*) FROM tgt_users) > 0
                  THEN ROUND(COUNT(DISTINCT r.user_id)::NUMERIC / (SELECT COUNT(*) FROM tgt_users) * 100, 1)
                  ELSE 0
             END AS participation_rate,
             COUNT(*)::BIGINT AS chapters
      FROM pattern_records r
      GROUP BY r.read_date, r.hour_num
      HAVING COUNT(DISTINCT r.user_id) > 0
      ORDER BY COUNT(DISTINCT r.user_id) DESC, COUNT(*) DESC, r.read_date DESC, r.hour_num ASC
      LIMIT 5
    ) sub
  ),
  -- 25. 비하인드 통계 6: 월별 최고 동참일 (각 달의 1위, 일괄 등록 세션 제외, daily_pattern_agg 재사용)
  behind_monthly_peak_attendance_days AS (
    SELECT COALESCE(JSONB_AGG(sub ORDER BY month ASC), '[]'::JSONB) AS json_val
    FROM (
      SELECT month,
             date,
             dow,
             user_count,
             total_users,
             participation_rate,
             chapters
      FROM (
        SELECT d.read_month AS month,
               d.read_date::TEXT AS date,
               (ARRAY['일','월','화','수','목','금','토'])[EXTRACT(DOW FROM d.read_date)::INT + 1] AS dow,
               d.users AS user_count,
               (SELECT COUNT(*)::INT FROM tgt_users) AS total_users,
               CASE WHEN (SELECT COUNT(*) FROM tgt_users) > 0
                    THEN ROUND(d.users::NUMERIC / (SELECT COUNT(*) FROM tgt_users) * 100, 1)
                    ELSE 0
               END AS participation_rate,
               d.chapters,
               ROW_NUMBER() OVER (
                 PARTITION BY d.read_month
                 ORDER BY d.users DESC, d.chapters DESC, d.read_date DESC
               ) AS rn
        FROM daily_pattern_agg d
        WHERE d.users > 0
      ) ranked
      WHERE rn = 1
      ORDER BY month ASC
    ) sub
  )
  SELECT jsonb_build_object(
    'stats_version', 'ver.1.11.261210.1605',
    'personal_progress', (SELECT COALESCE(JSONB_AGG(TO_JSONB(up) ORDER BY up.total_count DESC, up.nickname, up.user_id), '[]'::JSONB) FROM user_progress up),
    'ministry', jsonb_build_object(
      'code_cd', p_ministry_cd,
      'code_nm', (SELECT ministry_nm FROM ministry_info),
      'description', (SELECT ministry_desc FROM ministry_info)
    ),
    'period_basis', 'plan_start_capped_card_end',
    'overview', (SELECT TO_JSONB(overview_data.*) FROM overview_data),
    'daily_trend', (SELECT json_val FROM daily_trend),
    'top_days', (SELECT json_val FROM top_days),
    'bottom_days', (SELECT json_val FROM bottom_days),
    'top_user_days', (SELECT json_val FROM top_user_days),
    'bottom_user_days', (SELECT json_val FROM bottom_user_days),
    'monthly', (SELECT json_val FROM monthly_data),
    'day_of_week', (SELECT json_val FROM dow_data),
    'hourly', (SELECT json_val FROM hourly_data),
    'groups', (SELECT json_val FROM groups_data),
    'finishers', jsonb_build_object(
      'all', (SELECT json_val FROM finishers_all),
      'ot', (SELECT json_val FROM finishers_ot),
      'nt', (SELECT json_val FROM finishers_nt)
    ),
    'behind_stats', jsonb_build_object(
      'dawn_readers', (SELECT json_val FROM behind_dawn_readers),
      'late_night_readers', (SELECT json_val FROM behind_late_night_readers),
      'intensive_readers', (SELECT json_val FROM behind_intensive_readers),
      'consistent_readers', (SELECT json_val FROM behind_consistent_readers),
      'hottest_hours', (SELECT json_val FROM behind_hottest_hours),
      'monthly_peak_attendance_days', (SELECT json_val FROM behind_monthly_peak_attendance_days),
      'group_cohesion_details', jsonb_build_object(
        'daily_sync_rate', (SELECT json_val FROM behind_cohesion_daily_sync),
        'evenness_rate', (SELECT json_val FROM behind_cohesion_evenness),
        'co_read_days', (SELECT json_val FROM behind_cohesion_co_read_days)
      )
    )
  ) INTO v_result;

  RETURN v_result;
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_bible_reading_stats(TEXT, DATE) TO anon;
