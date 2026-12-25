-- Applied 12/24/2026 as migration "spotly_leads_test_routing".
-- Spotly leads: TEST ROUTING, every lead goes to Tracy only until launch.
-- At launch: switch this rule off and add Spotly copies of rules 5, 10 and 20.
insert into lead_flow_rules (company_id, priority, label, match_source, to_agent_id, return_pond_id)
select c.id, 4, 'Spotly (testing): every lead → Tracy Adams', 'Spotly',
       (select id from agents where agent_number = '1100511'),
       (select p.id from ponds p join offices o on o.id = p.office_id where o.name = 'Martinsburg' limit 1)
from companies c where c.name = 'Blue Ribbon Realty'
  and not exists (select 1 from lead_flow_rules where match_source = 'Spotly');
-- lead_alert_on_event() was also changed: the email names Spotly for Spotly leads and says "wants" for saved searches.
