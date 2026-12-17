-- =====================================================================
--  CANTINA PILETA - CRC  ·  Script v9 (presidente ve compras, deuda, carta con precios y valor del stock)
--  Pegá todo en Supabase > SQL Editor > New query > Run.
--  Pasa las compras cargadas al formato nuevo (no se pierde nada).
--  Los PIN que ya cambiaste se mantienen. Se puede volver a correr sin borrar nada.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- Migración desde la versión 1 (solo si existe la tabla vieja) ----------
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'pileta_productos' and column_name = 'unidad') then
    drop table if exists pileta_conteos, pileta_compras, pileta_dias, pileta_productos, pileta_movs cascade;
  end if;
end $$;

-- Borra las funciones viejas (se vuelven a crear abajo)
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'pileta\_%' loop
    execute 'drop function ' || f.sig;
  end loop;
end $$;

-- ---------- TABLAS ----------
-- Insumos: lo que se compra y se cuenta
create table if not exists pileta_insumos (
  id        bigint generated always as identity primary key,
  orden     int     not null default 0,
  categoria text    not null default '',
  nombre    text    not null,
  unidad    text    not null default 'unidades',
  costo     numeric not null default 0,      -- costo por unidad (última compra)
  diario    boolean not null default true,   -- se cuenta todos los días
  activo    boolean not null default true
);
alter table pileta_insumos add column if not exists minimo numeric not null default 0;   -- aviso de stock bajo

-- Carta: lo que se vende
create table if not exists pileta_productos (
  id        bigint generated always as identity primary key,
  orden     int     not null default 0,
  categoria text    not null default '',
  nombre    text    not null,
  precio    numeric not null default 0,
  insumo_id bigint  references pileta_insumos(id),  -- insumo principal (define cuántos se vendieron)
  rinde     numeric not null default 1,             -- ventas por cada unidad del insumo principal
  extra     numeric not null default 0,             -- costo fijo extra por venta (aderezos, hielo...)
  activo    boolean not null default true
);

-- Receta: otros insumos que lleva cada venta (además del principal)
create table if not exists pileta_receta (
  producto_id bigint  not null references pileta_productos(id) on delete cascade,
  insumo_id   bigint  not null references pileta_insumos(id),
  cantidad    numeric not null,
  primary key (producto_id, insumo_id)
);

create table if not exists pileta_dias (
  fecha      date primary key,
  cerrado    boolean not null default false,
  inicial    boolean not null default false,
  efectivo   numeric not null default 0,
  cerrado_at timestamptz
);

create table if not exists pileta_conteos (
  fecha     date    not null references pileta_dias(fecha) on delete cascade,
  insumo_id bigint  not null references pileta_insumos(id),
  cantidad  numeric not null,
  primary key (fecha, insumo_id)
);

-- Precio y costo de cada producto al momento del cierre (para que no cambien los días viejos)
create table if not exists pileta_cierre_prod (
  fecha       date    not null references pileta_dias(fecha) on delete cascade,
  producto_id bigint  not null references pileta_productos(id) on delete cascade,
  precio      numeric not null,
  costo_unit  numeric not null,
  primary key (fecha, producto_id)
);

-- Compras: cabecera (fecha, proveedor, comprobante, pagada) + renglones
create table if not exists pileta_compra (
  id          bigint generated always as identity primary key,
  fecha       date    not null,
  proveedor   text    not null default '',
  comprobante text    not null default '',
  pagada      boolean not null default false,
  creada      timestamptz not null default now()
);
create table if not exists pileta_compra_item (
  id        bigint generated always as identity primary key,
  compra_id bigint  not null references pileta_compra(id) on delete cascade,
  insumo_id bigint  not null references pileta_insumos(id),
  cantidad  numeric not null check (cantidad > 0),
  monto     numeric not null default 0 check (monto >= 0)   -- $ total de ese renglón
);

-- Migración desde v2: pasa las compras viejas (una por fecha, "Sin proveedor")
do $$
declare f date; v_id bigint;
begin
  if to_regclass('public.pileta_compras') is not null then
    for f in select distinct fecha from pileta_compras order by fecha loop
      insert into pileta_compra(fecha, proveedor) values (f, 'Sin proveedor') returning id into v_id;
      insert into pileta_compra_item(compra_id, insumo_id, cantidad, monto)
      select v_id, insumo_id, cantidad, monto from pileta_compras where fecha = f and cantidad > 0;
    end loop;
    drop table pileta_compras;
  end if;
end $$;

create table if not exists pileta_movs (
  id     bigint generated always as identity primary key,
  fecha  date    not null,
  tipo   text    not null check (tipo in ('transferencia','gasto')),
  monto  numeric not null check (monto > 0),
  texto  text    not null default '',
  hora   timestamptz not null default now()
);

-- Descartes: lo que se tiró / se arruinó (no cuenta como vendido)
create table if not exists pileta_descartes (
  id        bigint generated always as identity primary key,
  fecha     date    not null,
  insumo_id bigint  not null references pileta_insumos(id),
  cantidad  numeric not null check (cantidad > 0),
  motivo    text    not null default '',
  quien     text    not null default 'empleada',
  visto     boolean not null default false,
  hora      timestamptz not null default now()
);

-- Ventas registradas por la empleada (o Joana)
create table if not exists pileta_ventas (
  id           bigint generated always as identity primary key,
  fecha        date    not null,
  hora         timestamptz not null default now(),
  medio        text    not null check (medio in ('efectivo','transferencia')),
  nombre       text    not null default '',
  total        numeric not null default 0,
  quien        text    not null default 'empleada',
  anulada      boolean not null default false,
  anulada_hora timestamptz,
  anulada_por  text,
  anulada_motivo text not null default ''
);
create table if not exists pileta_venta_items (
  id          bigint generated always as identity primary key,
  venta_id    bigint  not null references pileta_ventas(id) on delete cascade,
  producto_id bigint  not null references pileta_productos(id),
  cantidad    numeric not null check (cantidad > 0),
  precio      numeric not null,          -- precio unitario al momento de la venta
  costo_unit  numeric not null default 0 -- costo unitario al momento de la venta
);
-- Conteo de stock (semanal), independiente del cierre de caja
create table if not exists pileta_stock_conteos (
  fecha     date    not null,
  insumo_id bigint  not null references pileta_insumos(id),
  cantidad  numeric not null check (cantidad >= 0),
  quien     text    not null default 'admin',
  hora      timestamptz not null default now(),
  primary key (fecha, insumo_id)
);

create table if not exists pileta_pines (
  rol  text primary key,
  hash text not null
);

create table if not exists pileta_intentos (
  hora timestamptz not null default now()
);

alter table pileta_insumos     enable row level security;
alter table pileta_productos   enable row level security;
alter table pileta_receta      enable row level security;
alter table pileta_dias        enable row level security;
alter table pileta_conteos     enable row level security;
alter table pileta_cierre_prod enable row level security;
alter table pileta_compra      enable row level security;
alter table pileta_compra_item enable row level security;
alter table pileta_movs        enable row level security;
alter table pileta_descartes   enable row level security;
alter table pileta_ventas      enable row level security;
alter table pileta_venta_items enable row level security;
alter table pileta_stock_conteos enable row level security;
do $$ begin
  alter table pileta_pines drop constraint if exists pileta_pines_rol_check;
exception when others then null; end $$;
alter table pileta_pines       enable row level security;
alter table pileta_intentos    enable row level security;
revoke all on pileta_insumos, pileta_productos, pileta_receta, pileta_dias, pileta_conteos,
              pileta_cierre_prod, pileta_compra, pileta_compra_item, pileta_movs, pileta_descartes, pileta_ventas, pileta_venta_items, pileta_stock_conteos, pileta_pines, pileta_intentos
  from anon, authenticated;

-- ---------- CONTROL DE PIN (interno) ----------
create function pileta_rol(p_pin text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare r text;
begin
  delete from pileta_intentos where hora < now() - interval '1 day';
  if (select count(*) from pileta_intentos where hora > now() - interval '15 minutes') >= 10 then
    raise exception 'Demasiados intentos con PIN incorrecto. Esperá 15 minutos.';
  end if;
  select rol into r from pileta_pines where hash = crypt(coalesce(p_pin,''), hash) limit 1;
  if r is null then insert into pileta_intentos default values; end if;
  return r;
end $$;

-- ---------- PARA TODOS ----------
create function pileta_login(p_pin text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is null then return json_build_object('error','PIN incorrecto'); end if;
  return json_build_object('rol', r);
end $$;

-- Lo que ve la empleada de un día (sin montos esperados)
create function pileta_emp_dia(p_pin text, p_fecha date) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); d pileta_dias;
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  select * into d from pileta_dias where fecha = p_fecha;
  return json_build_object(
    'cerrado',  coalesce(d.cerrado, false),
    'efectivo', d.efectivo,
    'insumos', coalesce((select json_agg(json_build_object('id',id,'nombre',nombre,'unidad',unidad,'categoria',categoria) order by orden, id)
                         from pileta_insumos where activo and diario), '[]'::json),
    'movs', coalesce((select json_agg(json_build_object('id',id,'tipo',tipo,'monto',monto,'texto',texto,'hora',hora) order by hora)
                      from pileta_movs where fecha = p_fecha), '[]'::json),
    'descartes', coalesce((select json_agg(json_build_object('id',id,'insumo_id',insumo_id,'cantidad',cantidad,'motivo',motivo,'hora',hora) order by hora)
                      from pileta_descartes where fecha = p_fecha), '[]'::json),
    'productos', coalesce((select json_agg(json_build_object('id',id,'nombre',nombre,'categoria',categoria,'precio',precio) order by orden, id)
                      from pileta_productos where activo), '[]'::json),
    'ventas', coalesce((select json_agg(json_build_object('id',v.id,'hora',v.hora,'medio',v.medio,'nombre',v.nombre,'total',v.total,
                      'anulada',v.anulada,'anulada_motivo',v.anulada_motivo,
                      'items',(select json_agg(json_build_object('producto_id',it.producto_id,'cantidad',it.cantidad,'precio',it.precio)) from pileta_venta_items it where it.venta_id = v.id))
                      order by v.hora) from pileta_ventas v where v.fecha = p_fecha), '[]'::json)
  );
end $$;

create function pileta_mov_guardar(p_pin text, p_id bigint, p_fecha date, p_tipo text, p_monto numeric, p_texto text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_fecha date;
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if p_id is not null then
    select fecha into v_fecha from pileta_movs where id = p_id;
    if not found then raise exception 'Ese movimiento ya no existe'; end if;
  else
    v_fecha := p_fecha;
  end if;
  if r <> 'admin' and exists (select 1 from pileta_dias where fecha in (v_fecha, p_fecha) and cerrado) then
    raise exception 'El día ya está cerrado';
  end if;
  if p_tipo not in ('transferencia','gasto') then raise exception 'Tipo inválido'; end if;
  if p_monto is null or p_monto <= 0 then raise exception 'El monto tiene que ser mayor a 0'; end if;
  if coalesce(trim(p_texto),'') = '' then
    raise exception '%', case when p_tipo = 'gasto' then 'Falta decir qué se compró' else 'Falta el nombre de quien pagó' end;
  end if;
  if p_id is null then
    insert into pileta_movs(fecha, tipo, monto, texto) values (p_fecha, p_tipo, p_monto, trim(p_texto));
  else
    update pileta_movs set fecha = p_fecha, tipo = p_tipo, monto = p_monto, texto = trim(p_texto) where id = p_id;
  end if;
  return json_build_object('ok', true);
end $$;

create function pileta_mov_borrar(p_pin text, p_id bigint) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_fecha date;
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  select fecha into v_fecha from pileta_movs where id = p_id;
  if not found then return json_build_object('ok', true); end if;
  if r <> 'admin' and exists (select 1 from pileta_dias where fecha = v_fecha and cerrado) then
    raise exception 'El día ya está cerrado';
  end if;
  delete from pileta_movs where id = p_id;
  return json_build_object('ok', true);
end $$;

-- Descartes (empleada o Joana). La empleada no puede tocar un día cerrado.
create function pileta_descarte_guardar(p_pin text, p_id bigint, p_fecha date, p_insumo bigint, p_cantidad numeric, p_motivo text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_fecha date;
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if p_id is not null then
    select fecha into v_fecha from pileta_descartes where id = p_id;
    if not found then raise exception 'Ese descarte ya no existe'; end if;
  else v_fecha := p_fecha; end if;
  if r <> 'admin' and exists (select 1 from pileta_dias where fecha in (v_fecha, p_fecha) and cerrado) then
    raise exception 'El día ya está cerrado';
  end if;
  if not exists (select 1 from pileta_insumos where id = p_insumo) then raise exception 'Elegí qué se descartó'; end if;
  if coalesce(p_cantidad,0) <= 0 then raise exception 'La cantidad tiene que ser mayor a 0'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Escribí el motivo (ej. se pusieron duros)'; end if;
  if p_id is null then
    insert into pileta_descartes(fecha, insumo_id, cantidad, motivo, quien, visto)
    values (p_fecha, p_insumo, p_cantidad, trim(p_motivo), r, r = 'admin');
  else
    update pileta_descartes set fecha = p_fecha, insumo_id = p_insumo, cantidad = p_cantidad, motivo = trim(p_motivo),
      visto = case when r = 'admin' then visto else false end
    where id = p_id;
  end if;
  return json_build_object('ok', true);
end $$;

create function pileta_descarte_borrar(p_pin text, p_id bigint) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_fecha date;
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  select fecha into v_fecha from pileta_descartes where id = p_id;
  if not found then return json_build_object('ok', true); end if;
  if r <> 'admin' and exists (select 1 from pileta_dias where fecha = v_fecha and cerrado) then raise exception 'El día ya está cerrado'; end if;
  delete from pileta_descartes where id = p_id;
  return json_build_object('ok', true);
end $$;

create function pileta_adm_descartes_visto(p_pin text, p_fecha date) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  update pileta_descartes set visto = true where fecha = p_fecha;
  return json_build_object('ok', true);
end $$;

-- Costo actual de 1 venta de un producto (interno)
create function pileta_costo_prod(p_id bigint) returns numeric
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select i.costo from pileta_insumos i where i.id = p.insumo_id), 0) / nullif(p.rinde, 0)
       + coalesce((select sum(rc.cantidad * i.costo) from pileta_receta rc join pileta_insumos i on i.id = rc.insumo_id where rc.producto_id = p.id), 0)
       + p.extra
  from pileta_productos p where p.id = p_id
$$;

-- Registrar una venta. p_items = [{producto_id, cantidad}]
create function pileta_venta_guardar(p_pin text, p_fecha date, p_medio text, p_nombre text, p_items jsonb) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_id bigint;
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if r <> 'admin' and exists (select 1 from pileta_dias where fecha = p_fecha and cerrado) then raise exception 'La caja de ese día ya está cerrada'; end if;
  if p_medio not in ('efectivo','transferencia') then raise exception 'Elegí efectivo o transferencia'; end if;
  if p_medio = 'transferencia' and coalesce(trim(p_nombre),'') = '' then raise exception 'Falta el nombre de quien transfirió'; end if;
  if jsonb_array_length(coalesce(p_items,'[]'::jsonb)) = 0 then raise exception 'La venta está vacía'; end if;
  if exists (select 1 from jsonb_array_elements(p_items) x
             where coalesce((x->>'cantidad')::numeric,0) <= 0
                or not exists (select 1 from pileta_productos p where p.id = (x->>'producto_id')::bigint)) then
    raise exception 'Revisá los productos de la venta';
  end if;
  insert into pileta_ventas(fecha, medio, nombre, quien) values (p_fecha, p_medio, coalesce(trim(p_nombre),''), r) returning id into v_id;
  insert into pileta_venta_items(venta_id, producto_id, cantidad, precio, costo_unit)
  select v_id, p.id, (x->>'cantidad')::numeric, p.precio, coalesce(pileta_costo_prod(p.id),0)
  from jsonb_array_elements(p_items) x join pileta_productos p on p.id = (x->>'producto_id')::bigint;
  update pileta_ventas set total = (select coalesce(sum(cantidad*precio),0) from pileta_venta_items where venta_id = v_id) where id = v_id;
  return json_build_object('ok', true, 'id', v_id);
end $$;

-- Anular una venta (queda registrada como anulada)
create function pileta_venta_anular(p_pin text, p_id bigint, p_motivo text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_fecha date;
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  select fecha into v_fecha from pileta_ventas where id = p_id;
  if not found then raise exception 'Esa venta no existe'; end if;
  if r <> 'admin' and exists (select 1 from pileta_dias where fecha = v_fecha and cerrado) then raise exception 'La caja de ese día ya está cerrada'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Escribí por qué se anula'; end if;
  update pileta_ventas set anulada = true, anulada_hora = now(), anulada_por = r, anulada_motivo = trim(p_motivo) where id = p_id;
  return json_build_object('ok', true);
end $$;

-- Cerrar la caja del día (solo efectivo)
create function pileta_cerrar_caja(p_pin text, p_fecha date, p_efectivo numeric) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if p_fecha is null then raise exception 'Falta la fecha'; end if;
  if coalesce(p_efectivo,-1) < 0 then raise exception 'Poné el efectivo (si no hay, 0)'; end if;
  if r <> 'admin' and exists (select 1 from pileta_dias where fecha = p_fecha and cerrado) then raise exception 'La caja de ese día ya está cerrada'; end if;
  insert into pileta_dias(fecha, cerrado, inicial, efectivo, cerrado_at) values (p_fecha, true, false, p_efectivo, now())
  on conflict (fecha) do update set cerrado = true, efectivo = excluded.efectivo, cerrado_at = now();
  return json_build_object('ok', true);
end $$;

-- Conteo de stock (semanal). Reemplaza el conteo de esa fecha.
create function pileta_conteo_stock(p_pin text, p_fecha date, p_conteos jsonb) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if p_fecha is null then raise exception 'Falta la fecha'; end if;
  if exists (select 1 from jsonb_each(coalesce(p_conteos,'{}'::jsonb)) e where (e.value #>> '{}')::numeric < 0) then
    raise exception 'No puede haber cantidades negativas';
  end if;
  delete from pileta_stock_conteos where fecha = p_fecha;
  insert into pileta_stock_conteos(fecha, insumo_id, cantidad, quien)
  select p_fecha, i.id, (e.value #>> '{}')::numeric, r
  from jsonb_each(coalesce(p_conteos,'{}'::jsonb)) e join pileta_insumos i on i.id = e.key::bigint;
  return json_build_object('ok', true);
end $$;

create function pileta_adm_borrar_conteo_stock(p_pin text, p_fecha date) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  delete from pileta_stock_conteos where fecha = p_fecha;
  return json_build_object('ok', true);
end $$;

-- Datos para el presidente (solo lectura, sin costos ni diferencias)
create function pileta_pres_datos(p_pin text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is null or r not in ('presidente','admin') then
    return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end);
  end if;
  return json_build_object(
    'insumos',   coalesce((select json_agg(json_build_object('id',id,'orden',orden,'categoria',categoria,'nombre',nombre,'unidad',unidad,'diario',diario,'activo',activo,'minimo',minimo,'costo',costo) order by orden, id) from pileta_insumos), '[]'::json),
    'productos', coalesce((select json_agg(json_build_object('id',id,'orden',orden,'categoria',categoria,'nombre',nombre,'insumo_id',insumo_id,'rinde',rinde,'activo',activo,'precio',precio) order by orden, id) from pileta_productos), '[]'::json),
    'receta',    coalesce((select json_agg(rc) from pileta_receta rc), '[]'::json),
    'dias',      coalesce((select json_agg(json_build_object('fecha',fecha,'cerrado',cerrado,'inicial',inicial,'efectivo',efectivo) order by fecha) from pileta_dias), '[]'::json),
    'conteos',   coalesce((select json_agg(c) from pileta_conteos c), '[]'::json),
    'cierre',    coalesce((select json_agg(json_build_object('fecha',fecha,'producto_id',producto_id,'precio',precio)) from pileta_cierre_prod), '[]'::json),
    'compras',   coalesce((select json_agg(json_build_object('compra_id', c.id, 'fecha', c.fecha, 'insumo_id', it.insumo_id, 'cantidad', it.cantidad, 'monto', it.monto))
                           from pileta_compra c join pileta_compra_item it on it.compra_id = c.id), '[]'::json),
    'compras_cab', coalesce((select json_agg(json_build_object('id', c.id, 'fecha', c.fecha, 'proveedor', c.proveedor, 'comprobante', c.comprobante, 'pagada', c.pagada,
                           'total', (select coalesce(sum(monto),0) from pileta_compra_item where compra_id = c.id)) order by c.fecha desc, c.id desc)
                           from pileta_compra c), '[]'::json),
    'movs',      coalesce((select json_agg(json_build_object('fecha',fecha,'tipo',tipo,'monto',monto,'texto','','hora',hora)) from pileta_movs where tipo = 'transferencia'), '[]'::json),
    'descartes', coalesce((select json_agg(json_build_object('fecha',fecha,'insumo_id',insumo_id,'cantidad',cantidad,'hora',hora,'visto',true)) from pileta_descartes), '[]'::json),
    'ventas',    coalesce((select json_agg(json_build_object('id',id,'fecha',fecha,'hora',hora,'medio',medio,'total',total,'anulada',anulada)) from pileta_ventas where not anulada), '[]'::json),
    'venta_items', coalesce((select json_agg(json_build_object('venta_id',it.venta_id,'producto_id',it.producto_id,'cantidad',it.cantidad,'precio',it.precio))
                           from pileta_venta_items it join pileta_ventas v on v.id = it.venta_id where not v.anulada), '[]'::json),
    'stock_conteos', coalesce((select json_agg(json_build_object('fecha',fecha,'insumo_id',insumo_id,'cantidad',cantidad)) from pileta_stock_conteos), '[]'::json)
  );
end $$;

-- Cerrar el día: conteo de insumos + efectivo. Guarda precio y costo de cada producto de ese momento.
create function pileta_cerrar_dia(p_pin text, p_fecha date, p_efectivo numeric, p_conteos jsonb, p_inicial boolean) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is null or r = 'presidente' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if r <> 'admin' then
    if exists (select 1 from pileta_dias where fecha = p_fecha and cerrado) then raise exception 'El día ya está cerrado'; end if;
    p_inicial := false;
  end if;
  if p_fecha is null then raise exception 'Falta la fecha'; end if;
  if coalesce(p_efectivo,0) < 0 then raise exception 'El efectivo no puede ser negativo'; end if;
  if exists (select 1 from pileta_insumos i where i.activo and i.diario and not (coalesce(p_conteos,'{}'::jsonb) ? i.id::text)) then
    raise exception 'Falta contar algún producto';
  end if;
  if exists (select 1 from jsonb_each(p_conteos) e where (e.value #>> '{}')::numeric < 0) then
    raise exception 'No puede haber cantidades negativas';
  end if;

  insert into pileta_dias(fecha, cerrado, inicial, efectivo, cerrado_at)
  values (p_fecha, true, coalesce(p_inicial,false), coalesce(p_efectivo,0), now())
  on conflict (fecha) do update set cerrado = true, inicial = excluded.inicial,
                                    efectivo = excluded.efectivo, cerrado_at = now();
  delete from pileta_conteos where fecha = p_fecha;
  insert into pileta_conteos(fecha, insumo_id, cantidad)
  select p_fecha, i.id, (e.value #>> '{}')::numeric
  from jsonb_each(p_conteos) e join pileta_insumos i on i.id = e.key::bigint;

  delete from pileta_cierre_prod where fecha = p_fecha;
  insert into pileta_cierre_prod(fecha, producto_id, precio, costo_unit)
  select p_fecha, p.id, p.precio,
         coalesce((select i.costo from pileta_insumos i where i.id = p.insumo_id), 0) / nullif(p.rinde, 0)
       + coalesce((select sum(rc.cantidad * i.costo) from pileta_receta rc join pileta_insumos i on i.id = rc.insumo_id
                   where rc.producto_id = p.id), 0)
       + p.extra
  from pileta_productos p;
  return json_build_object('ok', true);
end $$;

-- ---------- SOLO ADMINISTRADORA ----------
create function pileta_adm_todo(p_pin text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then
    return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end);
  end if;
  return json_build_object(
    'insumos',   coalesce((select json_agg(i order by i.orden, i.id) from pileta_insumos i), '[]'::json),
    'productos', coalesce((select json_agg(p order by p.orden, p.id) from pileta_productos p), '[]'::json),
    'receta',    coalesce((select json_agg(rc) from pileta_receta rc), '[]'::json),
    'dias',      coalesce((select json_agg(d order by d.fecha) from pileta_dias d), '[]'::json),
    'conteos',   coalesce((select json_agg(c) from pileta_conteos c), '[]'::json),
    'cierre',    coalesce((select json_agg(c) from pileta_cierre_prod c), '[]'::json),
    'compras',   coalesce((select json_agg(json_build_object('compra_id', c.id, 'fecha', c.fecha, 'insumo_id', it.insumo_id,
                                    'cantidad', it.cantidad, 'monto', it.monto) order by c.fecha, c.id, it.id)
                           from pileta_compra c join pileta_compra_item it on it.compra_id = c.id), '[]'::json),
    'compras_cab', coalesce((select json_agg(json_build_object('id', c.id, 'fecha', c.fecha, 'proveedor', c.proveedor,
                                    'comprobante', c.comprobante, 'pagada', c.pagada,
                                    'total', (select coalesce(sum(monto),0) from pileta_compra_item where compra_id = c.id)) order by c.fecha desc, c.id desc)
                           from pileta_compra c), '[]'::json),
    'movs',      coalesce((select json_agg(m order by m.hora) from pileta_movs m), '[]'::json),
    'descartes', coalesce((select json_agg(x order by x.hora) from pileta_descartes x), '[]'::json),
    'ventas',    coalesce((select json_agg(v order by v.hora) from pileta_ventas v), '[]'::json),
    'venta_items', coalesce((select json_agg(it) from pileta_venta_items it), '[]'::json),
    'stock_conteos', coalesce((select json_agg(c order by c.fecha) from pileta_stock_conteos c), '[]'::json)
  );
end $$;

create function pileta_adm_reabrir(p_pin text, p_fecha date) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  update pileta_dias set cerrado = false where fecha = p_fecha;
  return json_build_object('ok', true);
end $$;

-- Borra el cierre de un día (conteo y efectivo). Las transferencias y gastos quedan.
create function pileta_adm_borrar_cierre(p_pin text, p_fecha date) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  delete from pileta_dias where fecha = p_fecha;
  return json_build_object('ok', true);
end $$;

create function pileta_adm_insumo(p_pin text, p jsonb) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if coalesce(trim(p->>'nombre'),'') = '' then raise exception 'Falta el nombre'; end if;
  if coalesce((p->>'costo')::numeric, 0) < 0 then raise exception 'El costo no puede ser negativo'; end if;
  if (p->>'id') is null then
    insert into pileta_insumos(orden, categoria, nombre, unidad, costo, diario, activo, minimo)
    values ((select coalesce(max(orden),0)+1 from pileta_insumos), coalesce(p->>'categoria',''), trim(p->>'nombre'),
            coalesce(nullif(trim(p->>'unidad'),''),'unidades'), coalesce((p->>'costo')::numeric,0),
            coalesce((p->>'diario')::boolean,true), coalesce((p->>'activo')::boolean,true), greatest(coalesce((p->>'minimo')::numeric,0),0));
  else
    if not coalesce((p->>'diario')::boolean,true) and exists (select 1 from pileta_productos where insumo_id = (p->>'id')::bigint and activo) then
      raise exception 'Este insumo es el principal de un producto: tiene que tener control de stock';
    end if;
    update pileta_insumos set categoria = coalesce(p->>'categoria',''), nombre = trim(p->>'nombre'),
      unidad = coalesce(nullif(trim(p->>'unidad'),''),'unidades'), costo = coalesce((p->>'costo')::numeric,0),
      diario = coalesce((p->>'diario')::boolean,true), activo = coalesce((p->>'activo')::boolean,true),
      minimo = greatest(coalesce((p->>'minimo')::numeric,0),0)
    where id = (p->>'id')::bigint;
  end if;
  return json_build_object('ok', true);
end $$;

-- p: datos del producto; p_receta: [{"insumo_id":..,"cantidad":..}] (otros insumos, sin el principal)
create function pileta_adm_producto(p_pin text, p jsonb, p_receta jsonb) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_id bigint; v_ins bigint := (p->>'insumo_id')::bigint; v_act boolean := coalesce((p->>'activo')::boolean,true);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if coalesce(trim(p->>'nombre'),'') = '' then raise exception 'Falta el nombre'; end if;
  -- v_ins null = producto sin stock (ej. agua caliente)
  if v_ins is not null and not exists (select 1 from pileta_insumos where id = v_ins and diario) then
    raise exception 'El insumo principal tiene que tener control de stock';
  end if;
  if v_ins is null then p := jsonb_set(p, '{rinde}', '1'); end if;
  if coalesce((p->>'rinde')::numeric, 0) <= 0 then raise exception 'El rinde tiene que ser mayor a 0'; end if;
  if v_ins is not null and v_act and exists (select 1 from pileta_productos where insumo_id = v_ins and activo and id is distinct from (p->>'id')::bigint) then
    raise exception 'Ese insumo principal ya lo usa otro producto activo';
  end if;
  if (p->>'id') is null then
    insert into pileta_productos(orden, categoria, nombre, precio, insumo_id, rinde, extra, activo)
    values ((select coalesce(max(orden),0)+1 from pileta_productos), coalesce(p->>'categoria',''), trim(p->>'nombre'),
            coalesce((p->>'precio')::numeric,0), v_ins, (p->>'rinde')::numeric, coalesce((p->>'extra')::numeric,0), v_act)
    returning id into v_id;
  else
    v_id := (p->>'id')::bigint;
    update pileta_productos set categoria = coalesce(p->>'categoria',''), nombre = trim(p->>'nombre'),
      precio = coalesce((p->>'precio')::numeric,0), insumo_id = v_ins, rinde = (p->>'rinde')::numeric,
      extra = coalesce((p->>'extra')::numeric,0), activo = v_act
    where id = v_id;
  end if;
  delete from pileta_receta where producto_id = v_id;
  insert into pileta_receta(producto_id, insumo_id, cantidad)
  select v_id, (x->>'insumo_id')::bigint, sum((x->>'cantidad')::numeric)
  from jsonb_array_elements(coalesce(p_receta,'[]'::jsonb)) x
  where (x->>'insumo_id')::bigint is distinct from v_ins and coalesce((x->>'cantidad')::numeric,0) > 0
  group by (x->>'insumo_id')::bigint;
  return json_build_object('ok', true);
end $$;

-- Costo de un insumo = el de su última compra con $ (interno)
create function pileta_recalc_costo(p_insumo bigint) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v_costo numeric;
begin
  select it.monto / it.cantidad into v_costo
  from pileta_compra_item it join pileta_compra c on c.id = it.compra_id
  where it.insumo_id = p_insumo and it.monto > 0 and it.cantidad > 0
  order by c.fecha desc, c.id desc, it.id desc limit 1;
  if v_costo is not null then update pileta_insumos set costo = round(v_costo, 2) where id = p_insumo; end if;
end $$;

-- Guardar compra: p = {id?, fecha, proveedor, comprobante, pagada}; p_items = [{insumo_id, cantidad, monto}]
create function pileta_adm_compra_guardar(p_pin text, p jsonb, p_items jsonb) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_id bigint := (p->>'id')::bigint; v_ins bigint[];
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if (p->>'fecha') is null then raise exception 'Falta la fecha'; end if;
  if jsonb_array_length(coalesce(p_items,'[]'::jsonb)) = 0 then raise exception 'La compra no tiene nada cargado'; end if;
  if exists (select 1 from jsonb_array_elements(p_items) x
             where (x->>'insumo_id') is null or coalesce((x->>'cantidad')::numeric,0) <= 0 or coalesce((x->>'monto')::numeric,0) < 0) then
    raise exception 'Revisá los renglones: cada uno necesita insumo y cantidad mayor a 0';
  end if;
  if v_id is null then
    insert into pileta_compra(fecha, proveedor, comprobante, pagada)
    values ((p->>'fecha')::date, coalesce(trim(p->>'proveedor'),''), coalesce(trim(p->>'comprobante'),''), coalesce((p->>'pagada')::boolean,false))
    returning id into v_id;
  else
    if not exists (select 1 from pileta_compra where id = v_id) then raise exception 'Esa compra ya no existe'; end if;
    select array_agg(insumo_id) into v_ins from pileta_compra_item where compra_id = v_id;
    update pileta_compra set fecha = (p->>'fecha')::date, proveedor = coalesce(trim(p->>'proveedor'),''),
      comprobante = coalesce(trim(p->>'comprobante'),''), pagada = coalesce((p->>'pagada')::boolean,false)
    where id = v_id;
    delete from pileta_compra_item where compra_id = v_id;
  end if;
  insert into pileta_compra_item(compra_id, insumo_id, cantidad, monto)
  select v_id, (x->>'insumo_id')::bigint, (x->>'cantidad')::numeric, coalesce((x->>'monto')::numeric,0)
  from jsonb_array_elements(p_items) x;
  perform pileta_recalc_costo(i) from (select unnest(coalesce(v_ins,'{}')) i union select (x->>'insumo_id')::bigint from jsonb_array_elements(p_items) x) t;
  return json_build_object('ok', true, 'id', v_id);
end $$;

create function pileta_adm_compra_borrar(p_pin text, p_id bigint) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_ins bigint[];
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  select array_agg(insumo_id) into v_ins from pileta_compra_item where compra_id = p_id;
  delete from pileta_compra where id = p_id;
  perform pileta_recalc_costo(i) from unnest(coalesce(v_ins,'{}')) i;
  return json_build_object('ok', true);
end $$;

create function pileta_adm_compra_pagada(p_pin text, p_id bigint, p_pagada boolean) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  update pileta_compra set pagada = coalesce(p_pagada,false) where id = p_id;
  return json_build_object('ok', true);
end $$;

-- Eliminar insumo (con sus conteos, renglones de compra y lugares en recetas)
create function pileta_adm_insumo_borrar(p_pin text, p_id bigint) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin); v_prod text;
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  select nombre into v_prod from pileta_productos where insumo_id = p_id limit 1;
  if v_prod is not null then
    raise exception 'Lo usa como insumo principal el producto "%". Primero cambiá o eliminá ese producto.', v_prod;
  end if;
  delete from pileta_receta where insumo_id = p_id;
  delete from pileta_conteos where insumo_id = p_id;
  delete from pileta_descartes where insumo_id = p_id;
  delete from pileta_stock_conteos where insumo_id = p_id;
  delete from pileta_compra_item where insumo_id = p_id;
  delete from pileta_compra c where not exists (select 1 from pileta_compra_item it where it.compra_id = c.id);
  delete from pileta_insumos where id = p_id;
  return json_build_object('ok', true);
end $$;

-- Eliminar producto de la carta (con su receta)
create function pileta_adm_producto_borrar(p_pin text, p_id bigint) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if exists (select 1 from pileta_venta_items where producto_id = p_id) then
    raise exception 'Ese producto tiene ventas registradas: destildá "Activo" en vez de eliminarlo';
  end if;
  delete from pileta_productos where id = p_id;
  return json_build_object('ok', true);
end $$;

create function pileta_adm_pin(p_pin text, p_rol text, p_nuevo text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r text := pileta_rol(p_pin);
begin
  if r is distinct from 'admin' then return json_build_object('error', case when r is null then 'PIN incorrecto' else 'Sin permiso' end); end if;
  if p_rol not in ('admin','empleada','presidente') then raise exception 'Rol inválido'; end if;
  if p_nuevo !~ '^[0-9]{4,8}$' then raise exception 'El PIN tiene que tener entre 4 y 8 números'; end if;
  if exists (select 1 from pileta_pines where rol <> p_rol and hash = crypt(p_nuevo, hash)) then
    raise exception 'Los dos PIN tienen que ser distintos';
  end if;
  insert into pileta_pines(rol, hash) values (p_rol, crypt(p_nuevo, gen_salt('bf')))
  on conflict (rol) do update set hash = excluded.hash;
  return json_build_object('ok', true);
end $$;

revoke all on function pileta_rol(text) from public, anon, authenticated;
revoke all on function pileta_recalc_costo(bigint) from public, anon, authenticated;
revoke all on function pileta_costo_prod(bigint) from public, anon, authenticated;
grant execute on function
  pileta_login(text), pileta_emp_dia(text, date),
  pileta_mov_guardar(text, bigint, date, text, numeric, text), pileta_mov_borrar(text, bigint),
  pileta_cerrar_dia(text, date, numeric, jsonb, boolean),
  pileta_adm_todo(text), pileta_adm_reabrir(text, date), pileta_adm_borrar_cierre(text, date),
  pileta_adm_insumo(text, jsonb), pileta_adm_producto(text, jsonb, jsonb),
  pileta_adm_compra_guardar(text, jsonb, jsonb), pileta_adm_compra_borrar(text, bigint), pileta_adm_compra_pagada(text, bigint, boolean),
  pileta_adm_insumo_borrar(text, bigint), pileta_adm_producto_borrar(text, bigint),
  pileta_descarte_guardar(text, bigint, date, bigint, numeric, text), pileta_descarte_borrar(text, bigint), pileta_adm_descartes_visto(text, date),
  pileta_venta_guardar(text, date, text, text, jsonb), pileta_venta_anular(text, bigint, text), pileta_cerrar_caja(text, date, numeric),
  pileta_conteo_stock(text, date, jsonb), pileta_adm_borrar_conteo_stock(text, date), pileta_pres_datos(text),
  pileta_adm_pin(text, text, text)
to anon, authenticated;

-- ---------- DATOS INICIALES (solo si están vacías) ----------
insert into pileta_insumos(orden, categoria, nombre, unidad)
select * from (values
  (1,  'Snacks',  'Papas fritas 80 g',                'paquetes'),
  (2,  'Snacks',  'Tutucas 28 g',                     'paquetes'),
  (3,  'Snacks',  'Chizitos 80 g',                    'paquetes'),
  (4,  'Snacks',  'Palitos salados 115 g',            'paquetes'),
  (5,  'Bebidas', 'Lata Cola 354 cc',                 'latas'),
  (6,  'Bebidas', 'Lata Naranja 354 cc',              'latas'),
  (7,  'Bebidas', 'Lata Lima Limón 354 cc',           'latas'),
  (8,  'Bebidas', 'Agua saborizada Mixfrutal 500 cc', 'botellas'),
  (9,  'Bebidas', 'Jugo de frutas Mixfrutal 200 cc',  'unidades'),
  (10, 'Bebidas', 'Jugo en sobre',                    'sobres'),
  (11, 'Bebidas', 'Agua mineral 500 cc',              'botellas'),
  (12, 'Bebidas', 'Fernet',                           'botellas de 1 L'),
  (13, 'Helados', 'Palito bombón',                    'unidades'),
  (14, 'Helados', 'Palito de agua',                   'unidades'),
  (15, 'Helados', 'Juguitos congelados',              'unidades'),
  (16, 'Comida',  'Pan de pancho',                    'panes'),
  (17, 'Comida',  'Salchichas',                       'unidades'),
  (18, 'Comida',  'Papas congeladas',                 'bolsas')
) v(orden, categoria, nombre, unidad)
where not exists (select 1 from pileta_insumos);

insert into pileta_productos(orden, categoria, nombre, precio, insumo_id, rinde)
select v.orden, v.categoria, v.nombre, v.precio, i.id, v.rinde
from (values
  (1,  'Bebidas', 'Lata Cola',                 2000, 'Lata Cola 354 cc',                 1),
  (2,  'Bebidas', 'Lata Naranja',              2000, 'Lata Naranja 354 cc',              1),
  (3,  'Bebidas', 'Lata Lima Limón',           2000, 'Lata Lima Limón 354 cc',           1),
  (4,  'Bebidas', 'Agua saborizada Mixfrutal', 1500, 'Agua saborizada Mixfrutal 500 cc', 1),
  (5,  'Bebidas', 'Jugo de frutas Mixfrutal',  1000, 'Jugo de frutas Mixfrutal 200 cc',  1),
  (6,  'Bebidas', 'Jugo en sobre',             1000, 'Jugo en sobre',                    1),
  (7,  'Bebidas', 'Agua mineral',              1500, 'Agua mineral 500 cc',              1),
  (8,  'Bebidas', 'Fernet (jarro)',            6000, 'Fernet',                           11),
  (9,  'Helados', 'Palito bombón',             2000, 'Palito bombón',                    1),
  (10, 'Helados', 'Palito de agua',            1000, 'Palito de agua',                   1),
  (11, 'Helados', 'Juguitos congelados',        500, 'Juguitos congelados',              1),
  (12, 'Snacks',  'Papas fritas 80 g',         2500, 'Papas fritas 80 g',                1),
  (13, 'Snacks',  'Tutucas 28 g',              1000, 'Tutucas 28 g',                     1),
  (14, 'Snacks',  'Chizitos 80 g',             2000, 'Chizitos 80 g',                    1),
  (15, 'Snacks',  'Palitos salados 115 g',     2000, 'Palitos salados 115 g',            1),
  (16, 'Comida',  'Superpancho',               4000, 'Pan de pancho',                    1),
  (17, 'Comida',  'Cono de papas fritas',      4000, 'Papas congeladas',                 10)
) v(orden, categoria, nombre, precio, insumo, rinde)
join pileta_insumos i on i.nombre = v.insumo
where not exists (select 1 from pileta_productos);

-- Superpancho lleva 1 salchicha (control)
insert into pileta_receta(producto_id, insumo_id, cantidad)
select p.id, i.id, 1 from pileta_productos p, pileta_insumos i
where p.nombre = 'Superpancho' and i.nombre = 'Salchichas'
  and not exists (select 1 from pileta_receta);

-- PIN (solo si la tabla está vacía; si ya los cambiaste, no se tocan)
insert into pileta_pines(rol, hash) values
  ('admin',    extensions.crypt('111111', extensions.gen_salt('bf'))),
  ('empleada', extensions.crypt('222222', extensions.gen_salt('bf')))
on conflict (rol) do nothing;
