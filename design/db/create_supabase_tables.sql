begin;

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

set search_path = public, extensions;

do $$
begin
    if not exists (select 1 from pg_type where typname = 'user_role') then
        create type user_role as enum ('READER', 'LIBRARIAN', 'ADMIN');
    end if;

    if not exists (select 1 from pg_type where typname = 'user_status') then
        create type user_status as enum ('PENDING_CONFIRMATION', 'ACTIVE', 'DISABLED');
    end if;

    if not exists (select 1 from pg_type where typname = 'book_status') then
        create type book_status as enum ('AVAILABLE', 'UNAVAILABLE');
    end if;

    if not exists (select 1 from pg_type where typname = 'borrow_status') then
        create type borrow_status as enum ('PENDING', 'BORROWED', 'OVERDUE', 'RETURNED', 'REJECTED');
    end if;

    if not exists (select 1 from pg_type where typname = 'return_status') then
        create type return_status as enum ('PENDING', 'CONFIRMED', 'CANCELLED');
    end if;

    if not exists (select 1 from pg_type where typname = 'book_return_condition') then
        create type book_return_condition as enum ('NORMAL', 'DAMAGED', 'LOST');
    end if;

    if not exists (select 1 from pg_type where typname = 'fine_reason') then
        create type fine_reason as enum ('LATE_RETURN', 'DAMAGED_BOOK', 'LOST_BOOK');
    end if;

    if not exists (select 1 from pg_type where typname = 'fine_status') then
        create type fine_status as enum ('UNPAID', 'PENDING_CONFIRMATION', 'PAID', 'REJECTED');
    end if;
end $$;

create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
    new.updated_at = now();
    return new;
end;
$$;

create table if not exists public.users (
    id uuid primary key default gen_random_uuid(),
    email text not null unique,
    password_hash text not null,
    full_name text not null,
    phone text,
    address text,
    role user_role not null default 'READER',
    status user_status not null default 'PENDING_CONFIRMATION',
    email_verified_at timestamptz,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint users_full_name_length check (char_length(full_name) between 1 and 50),
    constraint users_password_hash_not_plain check (password_hash <> ''),
    constraint users_phone_length check (phone is null or char_length(phone) <= 20),
    constraint users_address_length check (address is null or char_length(address) <= 255)
);

create table if not exists public.categories (
    id uuid primary key default gen_random_uuid(),
    name text not null unique,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint categories_name_length check (char_length(name) between 1 and 50)
);

create table if not exists public.books (
    id uuid primary key default gen_random_uuid(),
    category_id uuid not null references public.categories(id) on update cascade on delete restrict,
    title text not null,
    author text not null,
    isbn text unique,
    publication_year integer not null,
    description text not null,
    total_quantity integer not null,
    available_quantity integer not null default 0,
    borrowed_quantity integer not null default 0,
    damaged_quantity integer not null default 0,
    lost_quantity integer not null default 0,
    status book_status not null default 'AVAILABLE',
    borrow_count integer not null default 0,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint books_title_length check (char_length(title) between 1 and 100),
    constraint books_author_length check (char_length(author) between 1 and 100),
    constraint books_description_length check (char_length(description) between 1 and 255),
    constraint books_publication_year_range check (publication_year between 1900 and extract(year from now())::integer),
    constraint books_total_quantity_positive check (total_quantity > 0),
    constraint books_quantities_non_negative check (
        available_quantity >= 0
        and borrowed_quantity >= 0
        and damaged_quantity >= 0
        and lost_quantity >= 0
        and borrow_count >= 0
    ),
    constraint books_quantities_not_exceed_total check (
        available_quantity + borrowed_quantity + damaged_quantity + lost_quantity <= total_quantity
    ),
    constraint books_isbn_format check (
        isbn is null
        or isbn ~ '^(97[89][- ]?)?[0-9][- 0-9]{8,}[0-9Xx]$'
    )
);

create table if not exists public.borrow_requests (
    id uuid primary key default gen_random_uuid(),
    reader_id uuid not null references public.users(id) on update cascade on delete restrict,
    book_id uuid not null references public.books(id) on update cascade on delete restrict,
    approved_by uuid references public.users(id) on update cascade on delete set null,
    status borrow_status not null default 'PENDING',
    requested_at date not null default current_date,
    borrowed_at date,
    due_date date,
    returned_at date,
    borrow_days integer not null default 14,
    extended_once boolean not null default false,
    rejection_reason text,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint borrow_requests_borrow_days_range check (borrow_days between 1 and 30),
    constraint borrow_requests_due_date_valid check (due_date is null or borrowed_at is null or due_date >= borrowed_at),
    constraint borrow_requests_returned_at_valid check (returned_at is null or borrowed_at is null or returned_at >= borrowed_at),
    constraint borrow_requests_rejection_reason_required check (
        (status <> 'REJECTED' and rejection_reason is null)
        or (status = 'REJECTED' and char_length(rejection_reason) between 1 and 500)
    )
);

create table if not exists public.return_requests (
    id uuid primary key default gen_random_uuid(),
    borrow_request_id uuid not null unique references public.borrow_requests(id) on update cascade on delete restrict,
    reader_id uuid not null references public.users(id) on update cascade on delete restrict,
    confirmed_by uuid references public.users(id) on update cascade on delete set null,
    status return_status not null default 'PENDING',
    book_condition book_return_condition,
    condition_note text,
    requested_at timestamptz not null default now(),
    confirmed_at timestamptz,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint return_requests_condition_for_confirmed check (
        status <> 'CONFIRMED'
        or (book_condition is not null and confirmed_at is not null)
    ),
    constraint return_requests_note_required_for_damage_or_loss check (
        book_condition not in ('DAMAGED', 'LOST')
        or (condition_note is not null and char_length(condition_note) between 1 and 500)
    )
);

create table if not exists public.fine_types (
    id uuid primary key default gen_random_uuid(),
    name text not null unique,
    amount numeric(12, 2) not null,
    reason fine_reason not null,
    effective_date date not null default current_date,
    active boolean not null default true,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint fine_types_name_length check (char_length(name) between 1 and 25),
    constraint fine_types_amount_positive check (amount > 0)
);

create table if not exists public.fines (
    id uuid primary key default gen_random_uuid(),
    reader_id uuid not null references public.users(id) on update cascade on delete restrict,
    borrow_request_id uuid references public.borrow_requests(id) on update cascade on delete restrict,
    return_request_id uuid references public.return_requests(id) on update cascade on delete restrict,
    fine_type_id uuid not null references public.fine_types(id) on update cascade on delete restrict,
    created_by uuid references public.users(id) on update cascade on delete set null,
    payment_confirmed_by uuid references public.users(id) on update cascade on delete set null,
    status fine_status not null default 'UNPAID',
    reason fine_reason not null,
    amount numeric(12, 2) not null,
    note text,
    fined_at timestamptz not null default now(),
    payment_marked_at timestamptz,
    payment_confirmed_at timestamptz,
    payment_rejection_reason text,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint fines_amount_positive check (amount > 0),
    constraint fines_note_length check (note is null or char_length(note) <= 500),
    constraint fines_payment_rejection_reason_required check (
        (status <> 'REJECTED' and payment_rejection_reason is null)
        or (status = 'REJECTED' and char_length(payment_rejection_reason) between 1 and 500)
    ),
    constraint fines_payment_confirmation_required check (
        status <> 'PAID'
        or (payment_confirmed_by is not null and payment_confirmed_at is not null)
    )
);

create index if not exists idx_users_role on public.users(role);
create index if not exists idx_users_status on public.users(status);
create index if not exists idx_books_category_id on public.books(category_id);
create index if not exists idx_books_title on public.books(title);
create index if not exists idx_books_author on public.books(author);
create index if not exists idx_borrow_requests_reader_id on public.borrow_requests(reader_id);
create index if not exists idx_borrow_requests_book_id on public.borrow_requests(book_id);
create index if not exists idx_borrow_requests_status on public.borrow_requests(status);
create index if not exists idx_return_requests_status on public.return_requests(status);
create index if not exists idx_fines_reader_id on public.fines(reader_id);
create index if not exists idx_fines_status on public.fines(status);
create index if not exists idx_fine_types_reason on public.fine_types(reason);

drop trigger if exists set_users_updated_at on public.users;
create trigger set_users_updated_at
before update on public.users
for each row execute function public.set_updated_at();

drop trigger if exists set_categories_updated_at on public.categories;
create trigger set_categories_updated_at
before update on public.categories
for each row execute function public.set_updated_at();

drop trigger if exists set_books_updated_at on public.books;
create trigger set_books_updated_at
before update on public.books
for each row execute function public.set_updated_at();

drop trigger if exists set_borrow_requests_updated_at on public.borrow_requests;
create trigger set_borrow_requests_updated_at
before update on public.borrow_requests
for each row execute function public.set_updated_at();

drop trigger if exists set_return_requests_updated_at on public.return_requests;
create trigger set_return_requests_updated_at
before update on public.return_requests
for each row execute function public.set_updated_at();

drop trigger if exists set_fine_types_updated_at on public.fine_types;
create trigger set_fine_types_updated_at
before update on public.fine_types
for each row execute function public.set_updated_at();

drop trigger if exists set_fines_updated_at on public.fines;
create trigger set_fines_updated_at
before update on public.fines
for each row execute function public.set_updated_at();

alter table public.users enable row level security;
alter table public.categories enable row level security;
alter table public.books enable row level security;
alter table public.borrow_requests enable row level security;
alter table public.return_requests enable row level security;
alter table public.fine_types enable row level security;
alter table public.fines enable row level security;

insert into public.users (
    id,
    email,
    password_hash,
    full_name,
    phone,
    address,
    role,
    status,
    email_verified_at
)
values
    (
        '00000000-0000-0000-0000-000000000101',
        'reader@example.com',
        crypt('Password123', gen_salt('bf')),
        'Nguyen Van Reader',
        '0900000001',
        '1 Nguyen Trai, Quan 1, TP HCM',
        'READER',
        'ACTIVE',
        now()
    ),
    (
        '00000000-0000-0000-0000-000000000102',
        'librarian@example.com',
        crypt('Password123', gen_salt('bf')),
        'Tran Thi Librarian',
        '0900000002',
        '2 Le Loi, Quan 1, TP HCM',
        'LIBRARIAN',
        'ACTIVE',
        now()
    ),
    (
        '00000000-0000-0000-0000-000000000103',
        'admin@example.com',
        crypt('Password123', gen_salt('bf')),
        'Le Van Admin',
        '0900000003',
        '3 Hai Ba Trung, Quan 1, TP HCM',
        'ADMIN',
        'ACTIVE',
        now()
    )
on conflict (id) do update set
    email = excluded.email,
    password_hash = excluded.password_hash,
    full_name = excluded.full_name,
    phone = excluded.phone,
    address = excluded.address,
    role = excluded.role,
    status = excluded.status,
    email_verified_at = excluded.email_verified_at;

insert into public.categories (id, name)
values ('00000000-0000-0000-0000-000000000201', 'Khoa hoc')
on conflict (id) do update set name = excluded.name;

insert into public.books (
    id,
    category_id,
    title,
    author,
    isbn,
    publication_year,
    description,
    total_quantity,
    available_quantity,
    borrowed_quantity,
    damaged_quantity,
    lost_quantity,
    status,
    borrow_count
)
values (
    '00000000-0000-0000-0000-000000000301',
    '00000000-0000-0000-0000-000000000201',
    'Lap trinh Node.js can ban',
    'Demo Author',
    '9786040000011',
    2024,
    'Sach mau dung de kiem thu quy trinh quan ly thu vien.',
    10,
    9,
    0,
    1,
    0,
    'AVAILABLE',
    1
)
on conflict (id) do update set
    category_id = excluded.category_id,
    title = excluded.title,
    author = excluded.author,
    isbn = excluded.isbn,
    publication_year = excluded.publication_year,
    description = excluded.description,
    total_quantity = excluded.total_quantity,
    available_quantity = excluded.available_quantity,
    borrowed_quantity = excluded.borrowed_quantity,
    damaged_quantity = excluded.damaged_quantity,
    lost_quantity = excluded.lost_quantity,
    status = excluded.status,
    borrow_count = excluded.borrow_count;

insert into public.borrow_requests (
    id,
    reader_id,
    book_id,
    approved_by,
    status,
    requested_at,
    borrowed_at,
    due_date,
    returned_at,
    borrow_days,
    extended_once
)
values (
    '00000000-0000-0000-0000-000000000401',
    '00000000-0000-0000-0000-000000000101',
    '00000000-0000-0000-0000-000000000301',
    '00000000-0000-0000-0000-000000000102',
    'RETURNED',
    current_date - 20,
    current_date - 19,
    current_date - 5,
    current_date - 1,
    14,
    false
)
on conflict (id) do update set
    reader_id = excluded.reader_id,
    book_id = excluded.book_id,
    approved_by = excluded.approved_by,
    status = excluded.status,
    requested_at = excluded.requested_at,
    borrowed_at = excluded.borrowed_at,
    due_date = excluded.due_date,
    returned_at = excluded.returned_at,
    borrow_days = excluded.borrow_days,
    extended_once = excluded.extended_once,
    rejection_reason = null;

insert into public.return_requests (
    id,
    borrow_request_id,
    reader_id,
    confirmed_by,
    status,
    book_condition,
    condition_note,
    requested_at,
    confirmed_at
)
values (
    '00000000-0000-0000-0000-000000000501',
    '00000000-0000-0000-0000-000000000401',
    '00000000-0000-0000-0000-000000000101',
    '00000000-0000-0000-0000-000000000102',
    'CONFIRMED',
    'DAMAGED',
    'Bia sach bi rach, can thu phi sua chua.',
    now() - interval '1 day',
    now()
)
on conflict (id) do update set
    borrow_request_id = excluded.borrow_request_id,
    reader_id = excluded.reader_id,
    confirmed_by = excluded.confirmed_by,
    status = excluded.status,
    book_condition = excluded.book_condition,
    condition_note = excluded.condition_note,
    requested_at = excluded.requested_at,
    confirmed_at = excluded.confirmed_at;

insert into public.fine_types (
    id,
    name,
    amount,
    reason,
    effective_date,
    active
)
values (
    '00000000-0000-0000-0000-000000000601',
    'Hu hong sach',
    50000,
    'DAMAGED_BOOK',
    current_date,
    true
)
on conflict (id) do update set
    name = excluded.name,
    amount = excluded.amount,
    reason = excluded.reason,
    effective_date = excluded.effective_date,
    active = excluded.active;

insert into public.fines (
    id,
    reader_id,
    borrow_request_id,
    return_request_id,
    fine_type_id,
    created_by,
    payment_confirmed_by,
    status,
    reason,
    amount,
    note,
    fined_at,
    payment_marked_at,
    payment_confirmed_at,
    payment_rejection_reason
)
values (
    '00000000-0000-0000-0000-000000000701',
    '00000000-0000-0000-0000-000000000101',
    '00000000-0000-0000-0000-000000000401',
    '00000000-0000-0000-0000-000000000501',
    '00000000-0000-0000-0000-000000000601',
    '00000000-0000-0000-0000-000000000102',
    null,
    'UNPAID',
    'DAMAGED_BOOK',
    50000,
    'Phi xu ly sach bi hu hong.',
    now(),
    null,
    null,
    null
)
on conflict (id) do update set
    reader_id = excluded.reader_id,
    borrow_request_id = excluded.borrow_request_id,
    return_request_id = excluded.return_request_id,
    fine_type_id = excluded.fine_type_id,
    created_by = excluded.created_by,
    payment_confirmed_by = excluded.payment_confirmed_by,
    status = excluded.status,
    reason = excluded.reason,
    amount = excluded.amount,
    note = excluded.note,
    fined_at = excluded.fined_at,
    payment_marked_at = excluded.payment_marked_at,
    payment_confirmed_at = excluded.payment_confirmed_at,
    payment_rejection_reason = excluded.payment_rejection_reason;

commit;
