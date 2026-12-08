--
-- PostgreSQL database dump
--

\restrict 3nKdHctacth8AiV17pjg0nsx8f1oksGOr5OsvaGdXX6bntwUVIXNssWDtLSF7JK

-- Dumped from database version 17.11
-- Dumped by pg_dump version 18.6 (Ubuntu 18.6-0ubuntu0.26.04.1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: agent_status; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.agent_status AS ENUM (
    'queued',
    'running',
    'proposed',
    'verified',
    'failed',
    'skipped',
    'pr_opened'
);


--
-- Name: analysis_status; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.analysis_status AS ENUM (
    'pending',
    'running',
    'completed',
    'failed'
);


--
-- Name: finding_status; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.finding_status AS ENUM (
    'open',
    'dismissed',
    'fixed'
);


--
-- Name: scan_tool; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.scan_tool AS ENUM (
    'ruff',
    'bandit',
    'gitleaks'
);


--
-- Name: severity_level; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.severity_level AS ENUM (
    'critical',
    'high',
    'medium',
    'low',
    'info'
);


--
-- Name: can_access_repo(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_access_repo(r_id bigint) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1
    from public.repositories r
    join public.installation_members m on m.installation_id = r.installation_id
    where r.id = r_id and m.user_id = auth.uid()
  );
$$;


--
-- Name: enforce_repo_limit(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.enforce_repo_limit() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
declare
  lim int;
  cnt int;
begin
  if new.analyze_enabled and (tg_op = 'INSERT' or not coalesce(old.analyze_enabled, false)) then
    -- serialise enables per installation so two clicks at once cannot both slip past the count
    perform pg_advisory_xact_lock(new.installation_id);

    select case plan when 'free' then 2 else 1000 end
      into lim from installations where id = new.installation_id;
    lim := coalesce(lim, 2);

    select count(*) into cnt from repositories
      where installation_id = new.installation_id
        and analyze_enabled
        and id is distinct from new.id;

    if cnt >= lim then
      raise exception 'repo_limit_reached';
    end if;
  end if;
  return new;
end $$;


--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into public.profiles (id, github_id, username, avatar_url, email)
  values (
    new.id,
    nullif(new.raw_user_meta_data->>'provider_id', '')::bigint,
    coalesce(new.raw_user_meta_data->>'user_name', new.raw_user_meta_data->>'preferred_username'),
    new.raw_user_meta_data->>'avatar_url',
    new.email
  )
  on conflict (id) do nothing;
  return new;
end;
$$;


--
-- Name: is_member(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_member(inst_id bigint) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.installation_members m
    where m.installation_id = inst_id and m.user_id = auth.uid()
  );
$$;


--
-- Name: set_agent_runs_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_agent_runs_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: agent_runs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.agent_runs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    repo_id bigint NOT NULL,
    pull_request_id bigint,
    created_by uuid,
    task text NOT NULL,
    status public.agent_status DEFAULT 'queued'::public.agent_status NOT NULL,
    proposal jsonb,
    verification jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    workflow_run_id bigint,
    head_sha text,
    head_branch text,
    report jsonb,
    stage text,
    error text
);


--
-- Name: code_edges; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.code_edges (
    id bigint NOT NULL,
    repo_id bigint NOT NULL,
    from_node_id bigint NOT NULL,
    to_node_id bigint,
    target_name text,
    kind text NOT NULL,
    commit_sha text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT code_edges_check CHECK (((to_node_id IS NOT NULL) OR (target_name IS NOT NULL)))
);


--
-- Name: code_edges_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.code_edges ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.code_edges_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: code_nodes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.code_nodes (
    id bigint NOT NULL,
    repo_id bigint NOT NULL,
    kind text NOT NULL,
    name text NOT NULL,
    qualified_name text NOT NULL,
    path text NOT NULL,
    language text,
    start_line integer NOT NULL,
    end_line integer NOT NULL,
    signature text,
    content_hash text NOT NULL,
    commit_sha text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT code_nodes_kind_check CHECK ((kind = ANY (ARRAY['file'::text, 'class'::text, 'function'::text, 'method'::text])))
);


--
-- Name: code_nodes_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.code_nodes ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.code_nodes_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.events (
    id bigint NOT NULL,
    installation_id bigint NOT NULL,
    repo_id bigint,
    type text NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.events_id_seq OWNED BY public.events.id;


--
-- Name: finding_states; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.finding_states (
    repo_id bigint NOT NULL,
    fingerprint text NOT NULL,
    status text NOT NULL,
    updated_by text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT finding_states_status_check CHECK ((status = ANY (ARRAY['resolved'::text, 'ignored'::text])))
);


--
-- Name: findings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.findings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    scan_id uuid NOT NULL,
    repo_id bigint NOT NULL,
    tool public.scan_tool NOT NULL,
    rule_id text,
    severity public.severity_level NOT NULL,
    title text NOT NULL,
    message text,
    file_path text,
    line_start integer,
    line_end integer,
    redacted_match text,
    fingerprint text,
    status public.finding_status DEFAULT 'open'::public.finding_status NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: installation_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.installation_members (
    user_id uuid NOT NULL,
    installation_id bigint NOT NULL,
    role text DEFAULT 'member'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: installations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.installations (
    id bigint NOT NULL,
    account_id bigint NOT NULL,
    account_login text NOT NULL,
    account_type text NOT NULL,
    suspended_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    plan text DEFAULT 'free'::text NOT NULL
);


--
-- Name: profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.profiles (
    id uuid NOT NULL,
    github_id bigint,
    username text,
    avatar_url text,
    email text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: pull_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pull_requests (
    id bigint NOT NULL,
    repo_id bigint NOT NULL,
    number integer NOT NULL,
    title text NOT NULL,
    state text NOT NULL,
    author_login text,
    base_branch text,
    head_sha text,
    html_url text,
    opened_at timestamp with time zone,
    merged_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: pull_requests_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.pull_requests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: pull_requests_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.pull_requests_id_seq OWNED BY public.pull_requests.id;


--
-- Name: quality_scans; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.quality_scans (
    id bigint NOT NULL,
    repo_id bigint NOT NULL,
    tool text NOT NULL,
    source text DEFAULT 'manual'::text NOT NULL,
    ref text,
    commit_sha text,
    pr_number integer,
    status text DEFAULT 'done'::text NOT NULL,
    finding_count integer DEFAULT 0 NOT NULL,
    result jsonb,
    error text,
    requested_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: quality_scans_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.quality_scans ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.quality_scans_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: repo_docs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.repo_docs (
    repo_id bigint NOT NULL,
    content_md text NOT NULL,
    sections jsonb DEFAULT '{}'::jsonb NOT NULL,
    commit_sha text NOT NULL,
    token_estimate integer,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: repositories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.repositories (
    id bigint NOT NULL,
    installation_id bigint NOT NULL,
    name text NOT NULL,
    full_name text NOT NULL,
    private boolean DEFAULT false NOT NULL,
    default_branch text DEFAULT 'main'::text NOT NULL,
    language text,
    analysis_status public.analysis_status DEFAULT 'pending'::public.analysis_status NOT NULL,
    last_analyzed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    analyze_enabled boolean DEFAULT false NOT NULL,
    index_status text DEFAULT 'pending'::text NOT NULL,
    last_indexed_at timestamp with time zone,
    enabled boolean DEFAULT false NOT NULL,
    CONSTRAINT repositories_index_status_check CHECK ((index_status = ANY (ARRAY['pending'::text, 'running'::text, 'completed'::text, 'failed'::text])))
);


--
-- Name: scans; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.scans (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    repo_id bigint NOT NULL,
    pull_request_id bigint,
    commit_sha text,
    tool public.scan_tool NOT NULL,
    status public.analysis_status DEFAULT 'pending'::public.analysis_status NOT NULL,
    summary jsonb DEFAULT '{}'::jsonb NOT NULL,
    started_at timestamp with time zone,
    finished_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: user_preferences; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_preferences (
    user_id uuid NOT NULL,
    email_failed_prs boolean DEFAULT true NOT NULL,
    email_high_findings boolean DEFAULT true NOT NULL,
    weekly_summary boolean DEFAULT false NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: webhook_deliveries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.webhook_deliveries (
    delivery_id text NOT NULL,
    event text NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.events ALTER COLUMN id SET DEFAULT nextval('public.events_id_seq'::regclass);


--
-- Name: pull_requests id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pull_requests ALTER COLUMN id SET DEFAULT nextval('public.pull_requests_id_seq'::regclass);


--
-- Name: agent_runs agent_runs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.agent_runs
    ADD CONSTRAINT agent_runs_pkey PRIMARY KEY (id);


--
-- Name: code_edges code_edges_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.code_edges
    ADD CONSTRAINT code_edges_pkey PRIMARY KEY (id);


--
-- Name: code_nodes code_nodes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.code_nodes
    ADD CONSTRAINT code_nodes_pkey PRIMARY KEY (id);


--
-- Name: code_nodes code_nodes_repo_id_path_qualified_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.code_nodes
    ADD CONSTRAINT code_nodes_repo_id_path_qualified_name_key UNIQUE (repo_id, path, qualified_name);


--
-- Name: code_nodes code_nodes_repo_qname_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.code_nodes
    ADD CONSTRAINT code_nodes_repo_qname_key UNIQUE (repo_id, qualified_name);


--
-- Name: events events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.events
    ADD CONSTRAINT events_pkey PRIMARY KEY (id);


--
-- Name: finding_states finding_states_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.finding_states
    ADD CONSTRAINT finding_states_pkey PRIMARY KEY (repo_id, fingerprint);


--
-- Name: findings findings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.findings
    ADD CONSTRAINT findings_pkey PRIMARY KEY (id);


--
-- Name: installation_members installation_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.installation_members
    ADD CONSTRAINT installation_members_pkey PRIMARY KEY (user_id, installation_id);


--
-- Name: installations installations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.installations
    ADD CONSTRAINT installations_pkey PRIMARY KEY (id);


--
-- Name: profiles profiles_github_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_github_id_key UNIQUE (github_id);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);


--
-- Name: pull_requests pull_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pull_requests
    ADD CONSTRAINT pull_requests_pkey PRIMARY KEY (id);


--
-- Name: pull_requests pull_requests_repo_id_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pull_requests
    ADD CONSTRAINT pull_requests_repo_id_number_key UNIQUE (repo_id, number);


--
-- Name: quality_scans quality_scans_one_per_tool; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.quality_scans
    ADD CONSTRAINT quality_scans_one_per_tool UNIQUE (repo_id, tool);


--
-- Name: quality_scans quality_scans_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.quality_scans
    ADD CONSTRAINT quality_scans_pkey PRIMARY KEY (id);


--
-- Name: repo_docs repo_docs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.repo_docs
    ADD CONSTRAINT repo_docs_pkey PRIMARY KEY (repo_id);


--
-- Name: repositories repositories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.repositories
    ADD CONSTRAINT repositories_pkey PRIMARY KEY (id);


--
-- Name: scans scans_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.scans
    ADD CONSTRAINT scans_pkey PRIMARY KEY (id);


--
-- Name: user_preferences user_preferences_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_preferences
    ADD CONSTRAINT user_preferences_pkey PRIMARY KEY (user_id);


--
-- Name: webhook_deliveries webhook_deliveries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_pkey PRIMARY KEY (delivery_id);


--
-- Name: agent_runs_queue_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX agent_runs_queue_idx ON public.agent_runs USING btree (task, status, created_at) WHERE (status = 'queued'::public.agent_status);


--
-- Name: agent_runs_repo_id_created_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX agent_runs_repo_id_created_at_idx ON public.agent_runs USING btree (repo_id, created_at DESC);


--
-- Name: agent_runs_task_workflow_run_uniq; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX agent_runs_task_workflow_run_uniq ON public.agent_runs USING btree (task, workflow_run_id) WHERE (workflow_run_id IS NOT NULL);


--
-- Name: code_edges_from_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX code_edges_from_idx ON public.code_edges USING btree (from_node_id);


--
-- Name: code_edges_repo_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX code_edges_repo_idx ON public.code_edges USING btree (repo_id);


--
-- Name: code_edges_to_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX code_edges_to_idx ON public.code_edges USING btree (to_node_id);


--
-- Name: code_nodes_repo_kind_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX code_nodes_repo_kind_idx ON public.code_nodes USING btree (repo_id, kind);


--
-- Name: code_nodes_repo_path_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX code_nodes_repo_path_idx ON public.code_nodes USING btree (repo_id, path);


--
-- Name: events_installation_id_created_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX events_installation_id_created_at_idx ON public.events USING btree (installation_id, created_at DESC);


--
-- Name: findings_repo_id_fingerprint_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX findings_repo_id_fingerprint_idx ON public.findings USING btree (repo_id, fingerprint) WHERE (fingerprint IS NOT NULL);


--
-- Name: findings_repo_id_status_severity_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX findings_repo_id_status_severity_idx ON public.findings USING btree (repo_id, status, severity);


--
-- Name: repositories_installation_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX repositories_installation_id_idx ON public.repositories USING btree (installation_id);


--
-- Name: scans_repo_id_created_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX scans_repo_id_created_at_idx ON public.scans USING btree (repo_id, created_at DESC);


--
-- Name: agent_runs agent_runs_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER agent_runs_set_updated_at BEFORE UPDATE ON public.agent_runs FOR EACH ROW EXECUTE FUNCTION public.set_agent_runs_updated_at();


--
-- Name: repositories repo_limit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER repo_limit BEFORE INSERT OR UPDATE ON public.repositories FOR EACH ROW EXECUTE FUNCTION public.enforce_repo_limit();


--
-- Name: agent_runs agent_runs_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.agent_runs
    ADD CONSTRAINT agent_runs_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE SET NULL;


--
-- Name: agent_runs agent_runs_pull_request_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.agent_runs
    ADD CONSTRAINT agent_runs_pull_request_id_fkey FOREIGN KEY (pull_request_id) REFERENCES public.pull_requests(id) ON DELETE SET NULL;


--
-- Name: agent_runs agent_runs_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.agent_runs
    ADD CONSTRAINT agent_runs_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: code_edges code_edges_from_node_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.code_edges
    ADD CONSTRAINT code_edges_from_node_id_fkey FOREIGN KEY (from_node_id) REFERENCES public.code_nodes(id) ON DELETE CASCADE;


--
-- Name: code_edges code_edges_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.code_edges
    ADD CONSTRAINT code_edges_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: code_edges code_edges_to_node_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.code_edges
    ADD CONSTRAINT code_edges_to_node_id_fkey FOREIGN KEY (to_node_id) REFERENCES public.code_nodes(id) ON DELETE CASCADE;


--
-- Name: code_nodes code_nodes_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.code_nodes
    ADD CONSTRAINT code_nodes_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: events events_installation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.events
    ADD CONSTRAINT events_installation_id_fkey FOREIGN KEY (installation_id) REFERENCES public.installations(id) ON DELETE CASCADE;


--
-- Name: events events_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.events
    ADD CONSTRAINT events_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: finding_states finding_states_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.finding_states
    ADD CONSTRAINT finding_states_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: findings findings_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.findings
    ADD CONSTRAINT findings_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: findings findings_scan_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.findings
    ADD CONSTRAINT findings_scan_id_fkey FOREIGN KEY (scan_id) REFERENCES public.scans(id) ON DELETE CASCADE;


--
-- Name: installation_members installation_members_installation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.installation_members
    ADD CONSTRAINT installation_members_installation_id_fkey FOREIGN KEY (installation_id) REFERENCES public.installations(id) ON DELETE CASCADE;


--
-- Name: installation_members installation_members_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.installation_members
    ADD CONSTRAINT installation_members_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: profiles profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: pull_requests pull_requests_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pull_requests
    ADD CONSTRAINT pull_requests_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: quality_scans quality_scans_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.quality_scans
    ADD CONSTRAINT quality_scans_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: repo_docs repo_docs_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.repo_docs
    ADD CONSTRAINT repo_docs_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: repositories repositories_installation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.repositories
    ADD CONSTRAINT repositories_installation_id_fkey FOREIGN KEY (installation_id) REFERENCES public.installations(id) ON DELETE CASCADE;


--
-- Name: scans scans_pull_request_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.scans
    ADD CONSTRAINT scans_pull_request_id_fkey FOREIGN KEY (pull_request_id) REFERENCES public.pull_requests(id) ON DELETE SET NULL;


--
-- Name: scans scans_repo_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.scans
    ADD CONSTRAINT scans_repo_id_fkey FOREIGN KEY (repo_id) REFERENCES public.repositories(id) ON DELETE CASCADE;


--
-- Name: user_preferences user_preferences_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_preferences
    ADD CONSTRAINT user_preferences_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: agent_runs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.agent_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: code_edges; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.code_edges ENABLE ROW LEVEL SECURITY;

--
-- Name: code_nodes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.code_nodes ENABLE ROW LEVEL SECURITY;

--
-- Name: events; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.events ENABLE ROW LEVEL SECURITY;

--
-- Name: finding_states; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.finding_states ENABLE ROW LEVEL SECURITY;

--
-- Name: findings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.findings ENABLE ROW LEVEL SECURITY;

--
-- Name: user_preferences insert own preferences; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "insert own preferences" ON public.user_preferences FOR INSERT WITH CHECK ((user_id = auth.uid()));


--
-- Name: installation_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.installation_members ENABLE ROW LEVEL SECURITY;

--
-- Name: installations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.installations ENABLE ROW LEVEL SECURITY;

--
-- Name: agent_runs members read agent runs; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "members read agent runs" ON public.agent_runs FOR SELECT USING (public.can_access_repo(repo_id));


--
-- Name: events members read events; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "members read events" ON public.events FOR SELECT USING (public.is_member(installation_id));


--
-- Name: findings members read findings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "members read findings" ON public.findings FOR SELECT USING (public.can_access_repo(repo_id));


--
-- Name: installations members read installations; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "members read installations" ON public.installations FOR SELECT USING (public.is_member(id));


--
-- Name: pull_requests members read pull requests; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "members read pull requests" ON public.pull_requests FOR SELECT USING (public.can_access_repo(repo_id));


--
-- Name: repositories members read repositories; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "members read repositories" ON public.repositories FOR SELECT USING (public.is_member(installation_id));


--
-- Name: scans members read scans; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "members read scans" ON public.scans FOR SELECT USING (public.can_access_repo(repo_id));


--
-- Name: repositories members update analyze flag; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "members update analyze flag" ON public.repositories FOR UPDATE USING (public.is_member(installation_id)) WITH CHECK (public.is_member(installation_id));


--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: pull_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pull_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: quality_scans; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.quality_scans ENABLE ROW LEVEL SECURITY;

--
-- Name: code_nodes read nodes of visible repos; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "read nodes of visible repos" ON public.code_nodes FOR SELECT USING ((EXISTS ( SELECT 1
   FROM public.repositories r
  WHERE (r.id = code_nodes.repo_id))));


--
-- Name: installation_members read own memberships; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "read own memberships" ON public.installation_members FOR SELECT USING ((user_id = auth.uid()));


--
-- Name: user_preferences read own preferences; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "read own preferences" ON public.user_preferences FOR SELECT USING ((user_id = auth.uid()));


--
-- Name: profiles read own profile; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "read own profile" ON public.profiles FOR SELECT USING ((id = auth.uid()));


--
-- Name: repo_docs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.repo_docs ENABLE ROW LEVEL SECURITY;

--
-- Name: repositories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.repositories ENABLE ROW LEVEL SECURITY;

--
-- Name: scans; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.scans ENABLE ROW LEVEL SECURITY;

--
-- Name: user_preferences update own preferences; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "update own preferences" ON public.user_preferences FOR UPDATE USING ((user_id = auth.uid())) WITH CHECK ((user_id = auth.uid()));


--
-- Name: user_preferences; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_preferences ENABLE ROW LEVEL SECURITY;

--
-- Name: webhook_deliveries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.webhook_deliveries ENABLE ROW LEVEL SECURITY;

--
-- PostgreSQL database dump complete
--

\unrestrict 3nKdHctacth8AiV17pjg0nsx8f1oksGOr5OsvaGdXX6bntwUVIXNssWDtLSF7JK

