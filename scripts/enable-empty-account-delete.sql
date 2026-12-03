-- Run once in the same Supabase project as the Mac ledger.
-- This script only installs the RPC and its grants. It does not call the RPC.
begin;

create or replace function public.finance_board_delete_empty_account(
    p_id uuid, p_name text, p_currency text
) returns boolean
language plpgsql
volatile
security invoker
set search_path = ''
set row_security = off
as $$
begin
    -- The FK's key-share lock on inserts conflicts with FOR UPDATE.
    -- A separate statement after the lock must see recently committed trades.
    if current_setting('transaction_isolation') <> 'read committed' then
        raise exception 'Account deletion requires read committed isolation';
    end if;

    perform 1 from public.accounts
     where id = p_id and name = p_name and currency = p_currency
       for update;
    if not found then
        return false;
    end if;

    if exists (select 1 from public.transactions where account_id = p_id) then
        return false;
    end if;

    delete from public.accounts where id = p_id;
    return found;
end;
$$;

revoke all on function public.finance_board_delete_empty_account(uuid, text, text)
    from public, anon, authenticated;
grant execute on function public.finance_board_delete_empty_account(uuid, text, text)
    to service_role;

notify pgrst, 'reload schema';
commit;
