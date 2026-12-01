-- Anketa o termínu: kdo z přihlášených už hlasoval
--
-- Pohled date_poll_voters vrací pro aktuální ročník jméno každého přihlášeného
-- a jen to, ZDA hlasoval (true/false). Jak hlasoval, se dál nezveřejňuje,
-- e-mail ani úroveň v pohledu nejsou. Jména jsou veřejná už v registrations_public.
--
-- Předpoklad: už proběhla migrace 20261117120000_date_poll.sql.

create view public.date_poll_voters as
select
  r.full_name,
  exists (select 1 from public.date_votes v where v.registration_id = r.id) as has_voted
from public.registrations r
where r.edition_id = (select e.id from public.editions e order by e.year desc limit 1);

comment on view public.date_poll_voters is
  'Anketa o termínu: přihlášení aktuálního ročníku a příznak, zda už hlasovali (ne jak). '
  'Záměrně běží s právy vlastníka: NEPŘEPÍNAT na security_invoker, jinak se seznam '
  'nenačte (anonym nesmí číst registrations ani date_votes).';

grant select on public.date_poll_voters to anon, authenticated;
