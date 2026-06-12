import { supabase } from './supabase';

// Supabase 결과를 axios 형태(response.data)로 래핑
const wrap = async (queryPromise) => {
  const { data, error } = await queryPromise;
  if (error) throw { response: { data: { error: error.message } } };
  return { data };
};

// PostgreSQL 예외 메시지에서 접두사 코드 제거
const parseDbError = (error) => {
  const raw = error?.message || '서버 오류';
  const msg = raw.replace(/^(WEEKEND_LIMIT|SATURDAY_LIMIT|NOT_FOUND):\s*/, '');
  throw { response: { data: { error: msg, code: 'WEEKEND_LIMIT' } } };
};

export const reservationsApi = {
  getAll: (params = {}) => {
    let q = supabase
      .from('reservations')
      .select('*, executives(name_ko, name_en, department)')
      .order('reservation_date', { ascending: true });

    if (params.type)   q = q.eq('type', params.type);
    if (params.status) q = q.eq('status', params.status);
    if (params.month && params.year) {
      const y = params.year;
      const m = String(params.month).padStart(2, '0');
      const lastDay = new Date(y, params.month, 0).getDate();
      q = q.gte('reservation_date', `${y}-${m}-01`)
           .lte('reservation_date', `${y}-${m}-${lastDay}`);
    }

    return wrap(q);
  },

  getOne: (id) => wrap(
    supabase
      .from('reservations')
      .select('*, executives(name_ko, name_en, department)')
      .eq('id', id)
      .single()
  ),

  create: async (data) => {
    const { data: result, error } = await supabase.rpc('create_reservation_safe', {
      p_executive_id:     data.executive_id,
      p_reservation_date: data.reservation_date,
      p_type:             data.type,
      p_status:           data.status || 'pending',
      p_notes:            data.notes  || null,
    });
    if (error) parseDbError(error);
    return { data: result };
  },

  update: async (id, data) => {
    const { data: result, error } = await supabase.rpc('update_reservation_safe', {
      p_id:               id,
      p_executive_id:     data.executive_id,
      p_reservation_date: data.reservation_date,
      p_type:             data.type,
      p_status:           data.status,
      p_notes:            data.notes || null,
    });
    if (error) parseDbError(error);
    return { data: result };
  },

  remove: (id) => wrap(
    supabase.from('reservations').delete().eq('id', id).select()
  ),

  updateStatus: (id, status) => wrap(
    supabase.from('reservations').update({ status }).eq('id', id).select().single()
  ),
};

export const executivesApi = {
  getAll: () => wrap(
    supabase.from('executives').select('*').eq('is_active', true).order('name_ko')
  ),

  create: (data) => wrap(
    supabase.from('executives').insert(data).select().single()
  ),

  update: (id, data) => wrap(
    supabase.from('executives').update(data).eq('id', id).select().single()
  ),

  remove: (id) => wrap(
    supabase.from('executives').update({ is_active: false }).eq('id', id).select().single()
  ),
};

export const statsApi = {
  getKpi: () => wrap(supabase.rpc('get_kpi_stats')),

  getExecutives: (year) => wrap(
    supabase.rpc('get_executive_stats', { p_year: year || new Date().getFullYear() })
  ),

  getMonthly: (year) => wrap(
    supabase.rpc('get_monthly_stats', { p_year: year || new Date().getFullYear() })
  ),
};
