-- =====================================================================
-- DIAGNÓSTICO: "Ritmo de Descarga" – dashboard compartido CLINKER FORTALEZA
-- Replica la lógica de src/app/compartido/clinker_fortaleza/[token]/page-client.js
-- (flujoPromedioPorHora, líneas 503-530) y busca datos que la distorsionen.
--
-- USO (Supabase > SQL Editor):
--   * Cada bloque (1 a 6) es una consulta independiente. Selecciona un bloque
--     y ejecútalo (el editor solo muestra el resultado de la última consulta).
--   * Cambia el token y el umbral de pausa en el CTE "params" de cada bloque
--     si hace falta.
--   * Solo LECTURA: no modifica nada.
--
-- Lógica del dashboard (sin filtros aplicados):
--   numerador   = SUMA(peso_neto) de viajes estado='COMPLETADO' (con o sin hora)
--   denominador = suma de minutos entre entradas consecutivas (ordenadas por
--                 fecha_entrada + hora_entrada), contando solo diferencias
--                 > 0 min y <= 1440 min (24 h); luego / 60
--   si hay < 2 viajes con hora o 0 horas  -> el KPI muestra total_neto (TM)
--   si fecha_entrada es NULL              -> el dashboard usa la fecha de HOY
-- =====================================================================





-- =====================================================================
-- BLOQUE 1: RESUMEN – valor que debería mostrar el dashboard + alternativas
-- =====================================================================
with params as (
  select '5ddd4b52-182a-4330-a405-77c42895f86e'::text as token,
         120 as umbral_pausa_min          -- pausas mayores a esto se consideran "paradas"
),
barco as (
  select b.id from barcos b, params p where b.token_compartido::text = p.token
),
viajes as (
  select v.*,
         coalesce(nullif(v.peso_neto::text, '')::numeric, 0) as peso_tm,
         coalesce(v.fecha_entrada::date, (now() at time zone 'America/El_Salvador')::date) as fecha_calc,
         nullif(trim(v.hora_entrada::text), '') as hora_txt
  from clinker_fortaleza_viajes v
  join barco b on v.barco_id = b.id
  where v.estado = 'COMPLETADO'
),
viajes_ts as (
  select *,
         case when hora_txt ~ '^([01]?\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?$'
              then fecha_calc + hora_txt::time end as ts
  from viajes
),
intervalos as (
  select *,
         floor(extract(epoch from ts - lag(ts) over (order by ts, correlativo)) / 60)::int as diff_min
  from viajes_ts
  where ts is not null
),
agg as (
  select
    (select count(*) from viajes_ts)                                         as viajes_completados,
    (select count(*) from viajes_ts where ts is not null)                    as viajes_con_hora_valida,
    (select count(*) from viajes_ts where hora_txt is null)                  as viajes_sin_hora,
    (select count(*) from viajes_ts where hora_txt is not null and ts is null) as viajes_hora_invalida,
    (select count(*) from viajes_ts where fecha_entrada is null)             as viajes_sin_fecha,
    (select sum(peso_tm) from viajes_ts)                                     as total_neto_tm,
    (select sum(peso_tm) from viajes_ts where ts is not null)                as total_neto_con_hora_tm,
    coalesce(sum(diff_min) filter (where diff_min > 0 and diff_min <= 1440), 0) as minutos_activos,
    count(*) filter (where diff_min = 0)                                     as intervalos_0min_descartados,
    count(*) filter (where diff_min > 1440)                                  as intervalos_mayor24h_descartados,
    coalesce(sum(diff_min) filter (where diff_min > 1440), 0)                as minutos_descartados_mayor24h,
    count(*) filter (where diff_min > (select umbral_pausa_min from params) and diff_min <= 1440) as pausas_largas_contadas,
    coalesce(sum(diff_min) filter (where diff_min > (select umbral_pausa_min from params) and diff_min <= 1440), 0) as minutos_en_pausas_largas,
    coalesce(sum(diff_min) filter (where diff_min > 0 and diff_min <= (select umbral_pausa_min from params)), 0) as minutos_sin_pausas_largas,
    min(ts) as primera_entrada,
    max(ts) as ultima_entrada
  from intervalos
)
select
  viajes_completados, viajes_con_hora_valida, viajes_sin_hora, viajes_hora_invalida, viajes_sin_fecha,
  round(total_neto_tm, 2)          as total_neto_tm,
  round(total_neto_con_hora_tm, 2) as total_neto_con_hora_tm,
  minutos_activos,
  round(minutos_activos / 60.0, 2) as horas_activas,
  -- === Valor que DEBE mostrar el KPI "Ritmo de Descarga" (sin filtros) ===
  case when viajes_con_hora_valida < 2 or minutos_activos = 0
       then round(total_neto_tm, 1)                       -- ojo: el dashboard muestra TM, no TM/h
       else round(total_neto_tm / (minutos_activos / 60.0), 1)
  end as ritmo_dashboard_tm_h,
  -- === Alternativas para comparar ===
  round(total_neto_con_hora_tm / nullif(minutos_activos / 60.0, 0), 1)      as ritmo_solo_viajes_con_hora,
  round(total_neto_tm / nullif(minutos_sin_pausas_largas / 60.0, 0), 1)     as ritmo_excluyendo_pausas_largas,
  round(total_neto_tm / nullif(extract(epoch from ultima_entrada - primera_entrada) / 3600.0, 0), 1) as ritmo_sobre_tiempo_total,
  intervalos_0min_descartados, intervalos_mayor24h_descartados, minutos_descartados_mayor24h,
  pausas_largas_contadas, minutos_en_pausas_largas,
  primera_entrada, ultima_entrada
from agg;


-- =====================================================================
-- BLOQUE 2: ANOMALÍAS POR VIAJE – registros con datos sospechosos
-- =====================================================================
with params as (
  select '5ddd4b52-182a-4330-a405-77c42895f86e'::text as token
),
barco as (
  select b.id from barcos b, params p where b.token_compartido::text = p.token
),
viajes as (
  select v.*,
         coalesce(nullif(v.peso_neto::text, '')::numeric, 0) as peso_tm,
         coalesce(v.fecha_entrada::date, (now() at time zone 'America/El_Salvador')::date) as fecha_calc,
         nullif(trim(v.hora_entrada::text), '') as hora_txt,
         upper(coalesce(v.tipo_unidad, 'VOLQUETA')) as tipo_calc,
         count(*) over (partition by v.correlativo) as rep_correlativo,
         count(*) over (partition by v.placa, v.fecha_entrada, v.hora_entrada) as rep_placa_fecha_hora
  from clinker_fortaleza_viajes v
  join barco b on v.barco_id = b.id
  where v.estado = 'COMPLETADO'
),
viajes_ts as (
  select *,
         case when hora_txt ~ '^([01]?\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?$'
              then fecha_calc + hora_txt::time end as ts
  from viajes
),
intervalos as (
  select id,
         lag(correlativo) over w as correlativo_anterior,
         floor(extract(epoch from ts - lag(ts) over w) / 60)::int as diff_min
  from viajes_ts
  where ts is not null
  window w as (order by ts, correlativo)
)
select * from (
  select v.correlativo, v.placa, v.tipo_calc as tipo_unidad, v.fecha_entrada, v.hora_entrada,
         round(v.peso_tm, 2) as peso_neto_tm, i.correlativo_anterior, i.diff_min,
         array_remove(array[
           case when v.fecha_entrada is null then 'SIN FECHA: el dashboard le pone la fecha de HOY' end,
           case when v.hora_txt is null then 'SIN HORA: suma TM pero no aporta tiempo (infla el ritmo)' end,
           case when v.hora_txt is not null and v.ts is null then 'HORA CON FORMATO INVALIDO: ' || v.hora_txt end,
           case when v.peso_tm <= 0 then 'PESO NETO NULO/CERO/NEGATIVO' end,
           case when v.tipo_calc = 'VOLQUETA' and v.peso_tm > 0 and (v.peso_tm < 14 or v.peso_tm > 18) then 'PESO FUERA DE RANGO VOLQUETA (14-18)' end,
           case when v.tipo_calc = 'TRAILETA' and v.peso_tm > 0 and (v.peso_tm < 22 or v.peso_tm > 26) then 'PESO FUERA DE RANGO TRAILETA (22-26)' end,
           case when v.peso_tm > 60 then 'PESO ABSURDO (>60 TM, ¿en kg?)' end,
           case when v.ts > (now() at time zone 'America/El_Salvador') then 'FECHA/HORA EN EL FUTURO' end,
           case when v.rep_correlativo > 1 then 'CORRELATIVO DUPLICADO' end,
           case when v.rep_placa_fecha_hora > 1 then 'POSIBLE VIAJE DUPLICADO (misma placa+fecha+hora)' end,
           case when i.diff_min = 0 then 'MISMA HORA QUE EL ANTERIOR (intervalo descartado)' end,
           case when i.diff_min > 1440 then 'SALTO > 24h (intervalo descartado)' end,
           case when i.diff_min > 180 and i.diff_min <= 1440 then 'PAUSA LARGA > 3h (SÍ se cuenta como tiempo activo)' end,
           case when i.correlativo_anterior > v.correlativo then 'ORDEN INVERTIDO: correlativo menor que el anterior en el tiempo (¿fecha/hora mal?)' end
         ], null) as problemas
  from viajes_ts v
  left join intervalos i on i.id = v.id
) x
where cardinality(problemas) > 0
order by correlativo;


-- =====================================================================
-- BLOQUE 3: DETALLE DE INTERVALOS – qué minutos cuenta y cuáles descarta
-- =====================================================================
with params as (
  select '5ddd4b52-182a-4330-a405-77c42895f86e'::text as token
),
barco as (
  select b.id from barcos b, params p where b.token_compartido::text = p.token
),
viajes_ts as (
  select v.correlativo, v.placa, v.fecha_entrada, v.hora_entrada,
         coalesce(nullif(v.peso_neto::text, '')::numeric, 0) as peso_tm,
         case when nullif(trim(v.hora_entrada::text), '') ~ '^([01]?\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?$'
              then coalesce(v.fecha_entrada::date, (now() at time zone 'America/El_Salvador')::date)
                   + trim(v.hora_entrada::text)::time end as ts
  from clinker_fortaleza_viajes v
  join barco b on v.barco_id = b.id
  where v.estado = 'COMPLETADO'
),
intervalos as (
  select *,
         lag(correlativo) over w as correlativo_anterior,
         lag(ts) over w as ts_anterior,
         floor(extract(epoch from ts - lag(ts) over w) / 60)::int as diff_min
  from viajes_ts
  where ts is not null
  window w as (order by ts, correlativo)
)
select row_number() over (order by ts, correlativo) as orden,
       correlativo, placa, ts as entrada, correlativo_anterior, ts_anterior as entrada_anterior,
       diff_min,
       case when diff_min is null then 'PRIMER VIAJE'
            when diff_min <= 0    then 'DESCARTADO (0 min)'
            when diff_min > 1440  then 'DESCARTADO (>24h)'
            else 'CONTADO' end as estado_intervalo,
       sum(case when diff_min > 0 and diff_min <= 1440 then diff_min else 0 end)
         over (order by ts, correlativo) as minutos_activos_acum,
       round(sum(peso_tm) over (order by ts, correlativo), 2) as tm_acum
from intervalos
order by orden;


-- =====================================================================
-- BLOQUE 4: TOP 20 PAUSAS MÁS LARGAS (las que más bajan el ritmo)
-- =====================================================================
with params as (
  select '5ddd4b52-182a-4330-a405-77c42895f86e'::text as token
),
barco as (
  select b.id from barcos b, params p where b.token_compartido::text = p.token
),
viajes_ts as (
  select v.correlativo, v.placa,
         case when nullif(trim(v.hora_entrada::text), '') ~ '^([01]?\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?$'
              then coalesce(v.fecha_entrada::date, (now() at time zone 'America/El_Salvador')::date)
                   + trim(v.hora_entrada::text)::time end as ts
  from clinker_fortaleza_viajes v
  join barco b on v.barco_id = b.id
  where v.estado = 'COMPLETADO'
),
intervalos as (
  select *,
         lag(correlativo) over w as correlativo_anterior,
         lag(ts) over w as ts_anterior,
         floor(extract(epoch from ts - lag(ts) over w) / 60)::int as diff_min
  from viajes_ts
  where ts is not null
  window w as (order by ts, correlativo)
)
select correlativo_anterior, ts_anterior as desde, correlativo, ts as hasta,
       diff_min, round(diff_min / 60.0, 2) as horas,
       case when diff_min > 1440 then 'DESCARTADO (>24h)' else 'CONTADO como tiempo activo' end as efecto
from intervalos
where diff_min is not null
order by diff_min desc
limit 20;


-- =====================================================================
-- BLOQUE 5: RITMO POR DÍA – para ver qué día "jala" el promedio
-- (equivale a aplicar el filtro de día en el dashboard)
-- =====================================================================
with params as (
  select '5ddd4b52-182a-4330-a405-77c42895f86e'::text as token
),
barco as (
  select b.id from barcos b, params p where b.token_compartido::text = p.token
),
viajes_ts as (
  select v.correlativo,
         coalesce(v.fecha_entrada::date, (now() at time zone 'America/El_Salvador')::date) as fecha_calc,
         coalesce(nullif(v.peso_neto::text, '')::numeric, 0) as peso_tm,
         case when nullif(trim(v.hora_entrada::text), '') ~ '^([01]?\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?$'
              then coalesce(v.fecha_entrada::date, (now() at time zone 'America/El_Salvador')::date)
                   + trim(v.hora_entrada::text)::time end as ts
  from clinker_fortaleza_viajes v
  join barco b on v.barco_id = b.id
  where v.estado = 'COMPLETADO'
),
intervalos as (
  -- el lag se calcula DENTRO del día, igual que cuando se filtra por día en el dashboard
  select *,
         floor(extract(epoch from ts - lag(ts) over (partition by fecha_calc order by ts, correlativo)) / 60)::int as diff_min
  from viajes_ts
)
select fecha_calc as fecha,
       count(*) as viajes,
       count(ts) as viajes_con_hora,
       round(sum(peso_tm), 2) as total_tm,
       min(ts)::time as primera, max(ts)::time as ultima,
       coalesce(sum(diff_min) filter (where diff_min > 0 and diff_min <= 1440), 0) as minutos_activos,
       case when count(ts) < 2 or coalesce(sum(diff_min) filter (where diff_min > 0 and diff_min <= 1440), 0) = 0
            then null
            else round(sum(peso_tm) / (sum(diff_min) filter (where diff_min > 0 and diff_min <= 1440) / 60.0), 1)
       end as ritmo_tm_h,
       max(diff_min) as pausa_max_min
from intervalos
group by fecha_calc
order by fecha_calc;


-- =====================================================================
-- BLOQUE 6: VIAJES QUE EL DASHBOARD IGNORA (estado distinto de COMPLETADO)
-- =====================================================================
with params as (
  select '5ddd4b52-182a-4330-a405-77c42895f86e'::text as token
),
barco as (
  select b.id from barcos b, params p where b.token_compartido::text = p.token
)
select coalesce(v.estado, '(NULL)') as estado,
       count(*) as viajes,
       round(sum(coalesce(nullif(v.peso_neto::text, '')::numeric, 0)), 2) as tm
from clinker_fortaleza_viajes v
join barco b on v.barco_id = b.id
group by 1
order by 2 desc;
