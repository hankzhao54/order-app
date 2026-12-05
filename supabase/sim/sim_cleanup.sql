-- Removes everything sim_month.sql created (listed in ordering._sim), then the helpers.
begin;
create temp table _sim_pairs on commit drop as
  select distinct location_id, catalog_item_id from ordering.stock_batches where id::text in (select ref from ordering._sim where kind = 'batch')
  union
  select distinct location_id, catalog_item_id from ordering.stock_moves where id::text in (select ref from ordering._sim where kind = 'move');

delete from ordering.stock_moves where id::text in (select ref from ordering._sim where kind = 'move')
   or order_item_id in (select i.id from ordering.order_items i where i.order_id::text in (select ref from ordering._sim where kind = 'order'));
delete from ordering.stock_batches where id::text in (select ref from ordering._sim where kind = 'batch');
delete from ordering.stock_reservations where order_item_id in (select i.id from ordering.order_items i where i.order_id::text in (select ref from ordering._sim where kind = 'order'));
delete from ordering.procurement_tasks where id::text in (select ref from ordering._sim where kind = 'task')
   or source_order_item_id in (select i.id from ordering.order_items i where i.order_id::text in (select ref from ordering._sim where kind = 'order'));
delete from ordering.order_items where order_id::text in (select ref from ordering._sim where kind = 'order');
delete from ordering.orders where id::text in (select ref from ordering._sim where kind = 'order');
delete from ordering.audit_log where id::text in (select ref from ordering._sim where kind = 'audit');

select ordering.sync_loc_qty(location_id, catalog_item_id) from _sim_pairs;
-- order numbers continue after the highest real order
select setval(pg_get_serial_sequence('ordering.orders', 'no'), greatest((select coalesce(max(no), 0) from ordering.orders), 1));

drop function if exists ordering._sim_week(date, boolean, float8);
drop function if exists ordering._sim_as(uuid);
drop function if exists ordering._sim_ts(date, time);
drop table if exists ordering._sim;
commit;
