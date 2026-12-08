-- Builds clean, typed tables in schema "fruitsys" from the raw Fruitsys export in fruitsys_raw.
-- Re-runnable: drops and rebuilds the fruitsys schema each time (fruitsys_raw is untouched).
drop schema if exists fruitsys cascade;
create schema fruitsys;

create or replace function fruitsys_raw.num(t text) returns numeric language sql immutable as $$
  select case when t ~ '^\s*-?[0-9]+([.,][0-9]+)?([eE][-+]?[0-9]+)?\s*$' then replace(trim(t), ',', '.')::numeric end $$;

create view fruitsys_raw.r as
  select p.source, (p.params->>'etterem')::int as etterem, (p.params->>'tipus')::int as ptipus, r
  from fruitsys_raw.pages p, jsonb_array_elements(p.rows) r;

create table fruitsys.restaurants (id int primary key, name text not null);
insert into fruitsys.restaurants values (1,'101tigris'),(2,'101express'),(3,'101Bistro etterem'),(4,'101bao');

create table fruitsys.vat as
  select distinct (r->>'afaid')::int id, r->>'afa_nev' name, fruitsys_raw.num(r->>'afa_ertek') rate, fruitsys_raw.num(r->>'eafa_ertek') rate_takeaway
  from fruitsys_raw.r where source='afa_query';

create table fruitsys.ingredient_groups as
  select (r->>'alapanyagcsoportid')::int id, r->>'alapanyagcsoportnev' name, nullif(r->>'szulo','')::int parent_id, (r->>'afa_id')::int vat_id
  from fruitsys_raw.r where source='alapanyagcsoportok';

create table fruitsys.ingredients as
  select (r->>'alapanyagid')::int id, trim(r->>'alapanyagnev') name, r->>'cikkszam' sku, r->>'alapanyagcsoportnev' group_name,
         (r->>'afaid')::int vat_id, r->>'afa_nev' vat_name, (r->>'tipus')::int type, r->>'kiszerelesnev' base_unit,
         (r->>'vanrec')::int = 1 as has_recipe
  from fruitsys_raw.r where source='alapanyag_query';
alter table fruitsys.ingredients add primary key (id);

create table fruitsys.ingredient_barcodes as
  select distinct (r->>'alapanyagid')::int ingredient_id, r->>'vonalkod' barcode, nullif(r->>'kiszerelesid','')::int unit_id, r->>'kiszerelesnev' unit_name
  from fruitsys_raw.r where source='alapanyag_vonalkod_query' and coalesce(r->>'vonalkod','') <> '';

create table fruitsys.units as
  select distinct etterem restaurant_id, (r->>'kiszerelesid')::int id, r->>'kiszerelesnev' name, nullif(r->>'kiszerelesalapid','')::int base_id,
         r->>'kiszerelesalapnev' base_name, fruitsys_raw.num(r->>'kiszerelesvaltoszam') factor, fruitsys_raw.num(r->>'alkiszdb') sub_count
  from fruitsys_raw.r where source='kiszereles_query';

create table fruitsys.purchase_prices as
  select trim(r->>'alapanyagnev') ingredient_name, r->>'kiszerelesnev' unit_name, r->>'alapanyagcsoport' group_name,
         fruitsys_raw.num(r->>'lastar') last_price, fruitsys_raw.num(r->>'elszamoloar') book_price, r->>'afa' vat
  from fruitsys_raw.r where source='beszerzesiarlista';

create table fruitsys.reorder_levels as
  select etterem restaurant_id, (r->>'alapanyagid')::int ingredient_id, r->>'nev' name, r->>'alapnev' unit, fruitsys_raw.num(r->>'rendszintalap') level_base,
         r - array['nev','alapnev','afa_nev','modo','alapanyagid','alapanyagcsoportid'] as per_warehouse
  from fruitsys_raw.r where source='rendelesi_szint_master';

create table fruitsys.warehouses as
  select (r->>'raktarid')::int id, r->>'raktarnev' name, r->>'raktarcim' address, r->>'raktartipus' type, (r->>'raktar_aktiv') active
  from fruitsys_raw.r where source='raktarak';

create table fruitsys.suppliers as
  select (r->>'partnerid')::int id, trim(r->>'partnernev') name, r->>'partneradoszam' tax_no, r->>'partnercim' address,
         r->>'partneremail' email, r->>'partnertelefon' phone, r->>'kapcsolat' contact, nullif(r->>'alap_bevraktar_id','')::int default_warehouse_id
  from fruitsys_raw.r where source='szallitok';

create table fruitsys.supplier_items as
  select distinct trim(r->>'partnernev') supplier_name, trim(r->>'alapanyag_neve') ingredient_name
  from fruitsys_raw.r where source='partneralapanyagmaster';

create table fruitsys.product_categories as
  select distinct etterem restaurant_id, (r->>'kategoriaid')::int id, r->>'kategorianev' name, (r->>'afa_id')::int vat_id
  from fruitsys_raw.r where source='termekkategoria_master';

create table fruitsys.products as
  select etterem restaurant_id, (r->>'termekid')::int id, trim(r->>'nev') name, r->>'kategorianev' category, r->>'afa_nev' vat_name,
         r->>'kiszerelesnev' unit, fruitsys_raw.num(r->>'pult_ar_1') price, (r->>'inaktiv') in ('1','true') inactive,
         r->>'vonalkod' barcode, r->>'ntak' ntak_category, (r->>'vanreceptura') in ('1','true') has_recipe
  from fruitsys_raw.r where source='termek_query';

create table fruitsys.product_prices as
  select etterem restaurant_id, (r->>'termekkiszerelesid')::int product_unit_id, trim(r->>'nev') name, r->>'kategorianev' category,
         r - array['nev','kategorianev','afa_nev','modo','etteremid','termekkiszerelesid','fifo'] as prices
  from fruitsys_raw.r where source='termekar_query';

create table fruitsys.modifier_groups as
  select etterem restaurant_id, (r->>'modcsoportid')::int id, r->>'modcsoportnev' name, (r->>'mindarab')::int min_qty, (r->>'maxdarab')::int max_qty
  from fruitsys_raw.r where source='modositocsop_query';

create table fruitsys.modifiers as
  select etterem restaurant_id, (r->>'modositoid')::int id, trim(r->>'modosito_nev') name, fruitsys_raw.num(r->>'felar') surcharge
  from fruitsys_raw.r where source='modosito_query';

create table fruitsys.recipe_lines as
  select etterem restaurant_id, (r->>'termekid')::int product_id, trim(r->>'termeknev') product_name, r->>'katnev' category,
         (r->>'tipus') kind, (r->>'alapanyagid')::int ingredient_id, trim(r->>'alapanyagnev') ingredient_name, r->>'kiszerelesnev' unit,
         fruitsys_raw.num(r->>'mennyiseg') qty, fruitsys_raw.num(r->>'recepturamennyiseg') recipe_qty,
         fruitsys_raw.num(r->>'eladasi_ar') sale_price, fruitsys_raw.num(r->>'netto') cost_net, fruitsys_raw.num(r->>'brutto') cost_gross
  from fruitsys_raw.r where source='recepturatetelek_query';

create table fruitsys.cost_calc as
  select etterem restaurant_id, ptipus kind, (r->>'termekid')::int product_id, trim(r->>'termeknev') name, r->>'kategorianev' category,
         r->>'kiszerelesnev' unit, fruitsys_raw.num(r->>'pultar') price, fruitsys_raw.num(r->>'fifonetto') cost_net, fruitsys_raw.num(r->>'fifo') cost_gross,
         fruitsys_raw.num(r->>'elabe') cost_pct, (r->>'inaktiv') in ('1','true') inactive
  from fruitsys_raw.r where source='kalkulacios_query';

create table fruitsys.stock_docs as
  select (r->>'tranzakciolistaid')::int id, r->>'tranzakciotipus' type, (r->>'datum')::timestamp at time zone 'Europe/Budapest' as at,
         nullif(r->>'partnerid','0')::int supplier_id, nullif(trim(r->>'partnernev'),'') supplier_name,
         nullif(r->>'raktarba_id','')::int to_warehouse_id, nullif(r->>'raktarbol_id','')::int from_warehouse_id,
         fruitsys_raw.num(r->>'osszeg') total_net, fruitsys_raw.num(r->>'osszegbrutto') total_gross,
         r->>'vszamlaszam' invoice_no, coalesce(r->>'megjegyzes', r->>'vmegjegyzes') note, (r->>'lezarva') = '1' closed
  from fruitsys_raw.r where source='tranzakcio_lista';
alter table fruitsys.stock_docs add primary key (id);

create table fruitsys.stock_doc_lines as
  select (r->>'_tid')::int doc_id, trim(r->>'alapanyag_neve') ingredient_name, r->>'alapanyag_kiszereles_nev' unit_name,
         fruitsys_raw.num(r->>'mennyiseg') qty, fruitsys_raw.num(r->>'tetelar') unit_price_net, fruitsys_raw.num(r->>'btetelar') unit_price_gross,
         fruitsys_raw.num(r->>'nertek') value_net, fruitsys_raw.num(r->>'bertek') value_gross, fruitsys_raw.num(r->>'afa_ertek') vat_rate,
         nullif(r->>'raktarid','')::int warehouse_id, r->>'raktarnev' warehouse_name
  from fruitsys_raw.r where source='tranzakcio_tetel';
create index on fruitsys.stock_doc_lines (doc_id);

create table fruitsys.workdays as
  select (r->>'etterem')::int restaurant_id, (r->>'munkanapid')::bigint id,
         (r->>'nyitas_ido')::timestamp at time zone 'Europe/Budapest' as opened_at,
         nullif(split_part(r->>'nyitzar',' - ',2),'')::timestamp at time zone 'Europe/Budapest' as closed_at
  from fruitsys_raw.r where source='munkanapok';

-- receipts stay in fruitsys_raw.receipts (no copy: saves ~200 MB); this view gives them clean names
create view fruitsys.receipts as
  select etterem restaurant_id, szamlakid id, munkanapid workday_id, datum at time zone 'Europe/Budapest' as closed_at,
         kezdoido at time zone 'Europe/Budapest' as opened_at, vegosszeg total, kedvezmeny discount, szervizdij service_fee,
         borravalo tip, asztal table_name, helyszin area, vendegszam guests, user_nev staff, felutok rung_by, gep_id terminal,
         nktakrsz ntak_no, vip, storno is_storno, extra
  from fruitsys_raw.receipts;
create index if not exists receipts_datum_idx on fruitsys_raw.receipts (datum);

-- printed lines: "~<qty>x~<pct>~<price>~<name>"; lines with empty price and an indented name are sub-items (menu parts / modifiers)
create table fruitsys.receipt_lines as
  select x.restaurant_id, x.receipt_id, x.line_no,
         fruitsys_raw.num(nullif(rtrim(split_part(x.l,'~',2),'x'),'')) qty,
         fruitsys_raw.num(nullif(split_part(x.l,'~',3),'')) pct,
         fruitsys_raw.num(nullif(split_part(x.l,'~',4),'')) amount,
         trim(split_part(x.l,'~',5)) item,
         split_part(x.l,'~',5) ~ '^\s{2,}' as is_sub
  from (select r.etterem restaurant_id, r.szamlakid receipt_id, t.n line_no, t.l
        from fruitsys_raw.receipts r, regexp_split_to_table(coalesce(r.lines,''), E'\r?\n') with ordinality t(l, n)
        where t.l like '~%') x;
create index on fruitsys.receipt_lines (restaurant_id, receipt_id);

-- daily sales per restaurant (fast reporting)
create view fruitsys.daily_sales as
  select restaurant_id, (closed_at at time zone 'Europe/Budapest')::date as day,
         count(*) filter (where not is_storno) receipts, sum(total) filter (where not is_storno) revenue,
         sum(discount) filter (where not is_storno) discounts, count(*) filter (where is_storno) storno_receipts
  from fruitsys.receipts group by 1, 2;

-- only signed-in staff with the admin role may read this data from the app
grant usage on schema fruitsys to authenticated;
do $$ declare t text; begin
  for t in select tablename from pg_tables where schemaname = 'fruitsys' loop
    execute format('alter table fruitsys.%I enable row level security', t);
    execute format('create policy admin_read on fruitsys.%I for select to authenticated using (ordering.my_role() = ''admin'')', t);
    execute format('grant select on fruitsys.%I to authenticated', t);
  end loop; end $$;
