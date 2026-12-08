-- One-off: bring Fruitsys master data into the order app (run after 011 and build_fruitsys.sql).
-- Safe to re-run: everything is keyed on fruitsys ids / names and uses "on conflict do nothing".
begin;

-- 1. sites <-> Fruitsys warehouses
update ordering.locations set fruitsys_warehouse_id = m.w
from (values ('CENTRAL',7),('BISTRO101',2),('Tigris101',3),('NEO101',5),('CZAKO',6),('tigris_bar',10),('TOM',11)) m(code,w)
where locations.code = m.code and locations.fruitsys_warehouse_id is null;

insert into ordering.locations (code, name_en, name_hu, is_central, is_active, fruitsys_warehouse_id)
select v.code, v.en, v.hu, false, true, v.w
from (values ('KARAVAN','Karaván','Karaván',8),('BLACKSWAN','Black Swan','Black Swan',4),('BISTRO_BAR','Bistro Bar','Bistro Bár',9)) v(code,en,hu,w)
where not exists (select 1 from ordering.locations l where l.fruitsys_warehouse_id = v.w or l.code = v.code);

-- 2. suppliers
insert into ordering.suppliers (name, contact, tax_no, email, phone, address, fruitsys_id, is_active)
select s.name, nullif(s.contact,''), nullif(s.tax_no,''), nullif(s.email,''), nullif(s.phone,''), nullif(s.address,''), s.id,
       exists (select 1 from fruitsys.stock_docs d where d.supplier_id = s.id and d.at > now() - interval '365 days')
from fruitsys.suppliers s
where s.name <> '' and not exists (select 1 from ordering.suppliers o where o.fruitsys_id = s.id or lower(o.name) = lower(s.name));

-- 3. items: what each site actually bought/moved in the last 12 months
create temp table _used on commit drop as
  select l.ingredient_name name, d.to_warehouse_id w, max(d.at) last_at
  from fruitsys.stock_doc_lines l join fruitsys.stock_docs d on d.id = l.doc_id
  where d.at > now() - interval '365 days'
  group by 1, 2;

-- pack factor per unit name, relative to its root unit (g, cl, db, adag ...): most common across restaurants
create temp table _uf on commit drop as
  select distinct on (name) name, factor,
         case when base_name is null or base_name in ('', 'Alap kiszerelés') then name else base_name end as root
  from (select name, factor, base_name, count(*) n from fruitsys.units where factor > 0 group by 1,2,3) x
  order by name, n desc;

-- factor of each (unit, item base unit) pair seen on documents; null when they measure different things
create temp table _rel on commit drop as
  select p.u, p.b, case when p.u = p.b then 1
    when coalesce(uu.root, p.u) = coalesce(bb.root, p.b) then coalesce(uu.factor, 1) / coalesce(bb.factor, 1) end as r
  from (select distinct l.unit_name u, i.base_unit b from fruitsys.stock_doc_lines l join fruitsys.ingredients i on i.name = l.ingredient_name) p
  left join _uf uu on uu.name = p.u left join _uf bb on bb.name = p.b;

-- 3a. link existing order-app items with the same name (only names that are unique in Fruitsys)
create temp table _uniq on commit drop as
  select min(id) id, lower(name) lname from fruitsys.ingredients group by lower(name) having count(*) = 1;
create temp table _link on commit drop as
  select distinct on (c.id) c.id cid, u.id fid from ordering.catalog_items c
  join _uniq u on u.lname = lower(trim(c.name_hu)) or u.lname = lower(trim(c.name_en))
  where c.fruitsys_id is null order by c.id, u.id;
update ordering.catalog_items c set fruitsys_id = l.fid
from (select distinct on (fid) cid, fid from _link order by fid, cid) l
where c.id = l.cid and not exists (select 1 from ordering.catalog_items c2 where c2.fruitsys_id = l.fid);

-- 3b. add the rest as purchased ingredients
insert into ordering.catalog_items (name_en, name_hu, kind, fruitsys_id, stock_unit, order_unit, vat_rate, is_active)
select i.name, i.name, 'ingredient', i.id, i.base_unit, i.base_unit,
       (select rate from fruitsys.vat v where v.id = i.vat_id limit 1), true
from fruitsys.ingredients i
where i.name in (select name from _used)
  and not exists (select 1 from ordering.catalog_items c where c.fruitsys_id = i.id);

-- 3c. last purchase price per stock unit (latest goods receipt line)
update ordering.catalog_items c set last_price = p.price, last_price_at = p.at
from (
  select distinct on (l.ingredient_name) l.ingredient_name name, d.at,
         l.unit_price_net / nullif(x.r, 0) price
  from fruitsys.stock_doc_lines l
  join fruitsys.stock_docs d on d.id = l.doc_id and d.type = 'bevetelezes'
  join fruitsys.ingredients i on i.name = l.ingredient_name
  join _rel x on x.u = l.unit_name and x.b = i.base_unit
  where l.unit_price_net > 0 and x.r is not null
  order by l.ingredient_name, d.at desc
) p, fruitsys.ingredients i
where i.name = p.name and c.fruitsys_id = i.id and p.price is not null and c.last_price is null;

-- 4. pack sizes seen on Fruitsys documents
insert into ordering.item_units (catalog_item_id, name, factor, sort)
select c.id, y.unit_name, y.factor, y.rn
from (
  select l.ingredient_name, l.unit_name, x.r factor,
         row_number() over (partition by l.ingredient_name order by count(*) desc) rn
  from fruitsys.stock_doc_lines l
  join fruitsys.ingredients i on i.name = l.ingredient_name
  join _rel x on x.u = l.unit_name and x.b = i.base_unit
  group by l.ingredient_name, l.unit_name, x.r
) y
join fruitsys.ingredients i on i.name = y.ingredient_name
join ordering.catalog_items c on c.fruitsys_id = i.id and c.kind = 'ingredient'
where y.factor > 0
on conflict (catalog_item_id, name) do nothing;

-- base unit always available
insert into ordering.item_units (catalog_item_id, name, factor, sort)
select c.id, c.stock_unit, 1, -1 from ordering.catalog_items c
where c.kind = 'ingredient' and coalesce(c.stock_unit,'') <> ''
on conflict (catalog_item_id, name) do nothing;

-- 5. put each ingredient on the count list of the sites that used it (qty 0 until the first count)
insert into ordering.location_stock (location_id, catalog_item_id, qty)
select distinct l.id, c.id, 0
from _used u
join ordering.locations l on l.fruitsys_warehouse_id = u.w
join fruitsys.ingredients i on i.name = u.name
join ordering.catalog_items c on c.fruitsys_id = i.id
on conflict (location_id, catalog_item_id) do nothing;

commit;

select
  (select count(*) from ordering.locations where fruitsys_warehouse_id is not null) sites_linked,
  (select count(*) from ordering.suppliers where fruitsys_id is not null) suppliers,
  (select count(*) from ordering.catalog_items where kind = 'product' and fruitsys_id is not null) products_linked,
  (select count(*) from ordering.catalog_items where kind = 'ingredient') ingredients,
  (select count(*) from ordering.catalog_items where kind = 'ingredient' and last_price is not null) with_price,
  (select count(*) from ordering.item_units) units,
  (select count(*) from ordering.location_stock) count_rows;
