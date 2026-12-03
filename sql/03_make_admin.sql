-- KoroMate 1.0 — make your account the admin
-- Run this ONLY after you have signed up in the app with the username below.
update public.profiles set is_admin = true where username = 'neo';
select username, is_admin from public.profiles where username = 'neo';
