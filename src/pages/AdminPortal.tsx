import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import type { FormEvent, ReactNode } from 'react'
import type { Session } from '@supabase/supabase-js'
import { NodaraLogo } from '../components/NodaraLogo'
import { supabase } from '../lib/supabase'
import type { EventRow, ProfileRow } from '../types/database'
import './AdminPortal.css'

type Props = { pathname: string; navigate: (path: string) => void }
type AdminEvent = EventRow & { review_status: 'pending_review' | 'approved' | 'declined' | null; submitted_at: string | null; reviewed_at: string | null; reviewed_by: string | null; decline_reason: string | null }
type ReviewRecord = { id: string; event_id: string; organizer_id: string; admin_id: string | null; revision_id?: string | null; previous_status: string | null; new_status: string; action: string; reason: string | null; created_at: string }
type EventRevision = { id: string; event_id: string; organizer_id: string; payload: Partial<EventRow>; status: string; submitted_at: string | null; created_at: string }
type ReviewTicketType = { id: string; name: string; price: number; currency: string; capacity: number | null; quantity_sold: number; quantity_reserved: number; active: boolean }
type OrganizerSummary = { organizer_id: string; full_name: string | null; username: string | null; created_at: string; submitted_events: number; approved_events: number; declined_events: number; total_count?: number }
type OverviewCounts = { events: number; pending: number; approved: number; declined: number; unpublished: number; organisers: number }
type AdminProfile = Pick<ProfileRow, 'id' | 'full_name' | 'username' | 'created_at'>
const navItems = [
  ['/admin', 'Overview'], ['/admin/event-approvals', 'Pending approvals'], ['/admin/approved-events', 'Approved events'],
  ['/admin/declined-events', 'Declined events'], ['/admin/organisers', 'Organisers'], ['/admin/review-history', 'Review history'],
] as const
const dateText = (value?: string | null) => value ? new Date(value).toLocaleString() : '—'
const reviewTitle = (event: AdminEvent) => event.status === 'cancelled' ? 'Cancelled' : event.review_status === 'pending_review' ? 'Pending review' : event.review_status === 'approved' || (!event.review_status && event.status === 'published') ? 'Approved' : event.review_status === 'declined' ? 'Declined' : 'Draft'

export function AdminPortal({ pathname, navigate }: Props) {
  const [session, setSession] = useState<Session | null>(null)
  const [authChecked, setAuthChecked] = useState(false)
  const [isAdmin, setIsAdmin] = useState(false)
  const [checkingRole, setCheckingRole] = useState(false)
  const [email, setEmail] = useState('')
  const [password, setPassword] = useState('')
  const [authError, setAuthError] = useState('')
  const [dataError, setDataError] = useState('')
  const [loading, setLoading] = useState(false)
  const [events, setEvents] = useState<AdminEvent[]>([])
  const [revisions, setRevisions] = useState<EventRevision[]>([])
  const [revisionsTotal, setRevisionsTotal] = useState(0)
  const [revisionPage, setRevisionPage] = useState(0)
  const [profiles, setProfiles] = useState<AdminProfile[]>([])
  const [organizers, setOrganizers] = useState<OrganizerSummary[]>([])
  const [organizerTotal, setOrganizerTotal] = useState(0)
  const [history, setHistory] = useState<ReviewRecord[]>([])
  const [counts, setCounts] = useState<OverviewCounts>({ events: 0, pending: 0, approved: 0, declined: 0, unpublished: 0, organisers: 0 })
  const [search, setSearch] = useState('')
  const [organizerSearch, setOrganizerSearch] = useState('')
  const [organizerPage, setOrganizerPage] = useState(0)
  const [locationFilter, setLocationFilter] = useState('')
  const [category, setCategory] = useState('')
  const [organizerFilter, setOrganizerFilter] = useState('')
  const [dateFrom, setDateFrom] = useState('')
  const [dateTo, setDateTo] = useState('')
  const [eventPage, setEventPage] = useState(0)
  const [eventTotal, setEventTotal] = useState(0)
  const [historyPage, setHistoryPage] = useState(0)
  const [historyTotal, setHistoryTotal] = useState(0)
  const [historyEventId, setHistoryEventId] = useState('')
  const [historyOrganizerId, setHistoryOrganizerId] = useState('')
  const [historyAdminId, setHistoryAdminId] = useState('')
  const [historyAction, setHistoryAction] = useState('')
  const [selected, setSelected] = useState<AdminEvent | null>(null)
  const [selectedRevisionId, setSelectedRevisionId] = useState<string | null>(null)
  const [reviewTicketTypes, setReviewTicketTypes] = useState<ReviewTicketType[]>([])
  const [ticketTypeError, setTicketTypeError] = useState('')
  const [reason, setReason] = useState('')
  const [busyId, setBusyId] = useState('')
  const [notice, setNotice] = useState('')
  const verificationSequence = useRef(0)

  const verify = useCallback(async (next: Session | null) => {
    const sequence = ++verificationSequence.current
    setSession(next); setAuthChecked(true); setIsAdmin(false); setAuthError('')
    if (!next?.user || !supabase) {
      setCheckingRole(false)
      setProfiles([]); setEvents([]); setRevisions([]); setHistory([]); setOrganizers([])
      setCounts({ events: 0, pending: 0, approved: 0, declined: 0, unpublished: 0, organisers: 0 })
      return
    }
    setCheckingRole(true)
    const { data, error } = await supabase.rpc('is_platform_admin')
    if (sequence !== verificationSequence.current) return
    setCheckingRole(false)
    if (!error) setIsAdmin(data === true)
    else setAuthError('Administrator access could not be verified. Try again later.')
  }, [])

  useEffect(() => {
    if (!supabase) { queueMicrotask(() => setAuthChecked(true)); return }
    let alive = true
    supabase.auth.getSession().then(({ data }) => { if (alive) void verify(data.session) })
    const { data: listener } = supabase.auth.onAuthStateChange((_event, next) => { if (alive) void verify(next) })
    return () => { alive = false; listener.subscription.unsubscribe() }
  }, [verify])

  const load = useCallback(async () => {
    if (!supabase || !isAdmin) return
    setLoading(true); setDataError('')
    const routeStatus = pathname === '/admin/event-approvals' ? 'pending_review'
      : pathname === '/admin/approved-events' ? 'approved'
        : pathname === '/admin/declined-events' ? 'declined' : null
    const eventListRoute = routeStatus !== null
    const organiserHistoryRoute = pathname === '/admin/organisers' && organizerFilter !== ''
    let eventQuery = supabase.from('events').select('*', { count: 'exact' }).order('created_at', { ascending: false })
    if (pathname === '/admin') eventQuery = eventQuery.eq('review_status', 'pending_review')
    if (routeStatus === 'pending_review' || routeStatus === 'declined') eventQuery = eventQuery.eq('review_status', routeStatus)
    if (routeStatus === 'approved') eventQuery = eventQuery.eq('status', 'published').or('review_status.eq.approved,review_status.is.null')
    if (organiserHistoryRoute) eventQuery = eventQuery.eq('organizer_id', organizerFilter)
    if (eventListRoute) {
      if (category) eventQuery = eventQuery.eq('category', category)
      if (organizerFilter) eventQuery = eventQuery.eq('organizer_id', organizerFilter)
      if (search.trim()) eventQuery = eventQuery.ilike('title', `%${search.trim()}%`)
      if (locationFilter.trim()) eventQuery = eventQuery.ilike('location', `%${locationFilter.trim()}%`)
      if (dateFrom) eventQuery = eventQuery.gte('start_date', `${dateFrom}T00:00:00.000Z`)
      if (dateTo) { const until = new Date(`${dateTo}T00:00:00.000Z`); until.setUTCDate(until.getUTCDate() + 1); eventQuery = eventQuery.lt('start_date', until.toISOString()) }
    }
    const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
    let historyQuery = supabase.from('event_review_history').select('*', { count: 'exact' }).order('created_at', { ascending: false })
    if (historyEventId && uuidPattern.test(historyEventId.trim())) historyQuery = historyQuery.eq('event_id', historyEventId.trim())
    if (historyOrganizerId && uuidPattern.test(historyOrganizerId.trim())) historyQuery = historyQuery.eq('organizer_id', historyOrganizerId.trim())
    if (historyAdminId && uuidPattern.test(historyAdminId.trim())) historyQuery = historyQuery.eq('admin_id', historyAdminId.trim())
    if (historyAction) historyQuery = historyQuery.eq('action', historyAction)
    if (dateFrom) historyQuery = historyQuery.gte('created_at', `${dateFrom}T00:00:00.000Z`)
    if (dateTo) { const until = new Date(`${dateTo}T00:00:00.000Z`); until.setUTCDate(until.getUTCDate() + 1); historyQuery = historyQuery.lt('created_at', until.toISOString()) }
    const pageSize = pathname === '/admin' ? 8 : 25
    const [eventResult, profileResult, historyResult, overviewResult, organizerResult, revisionResult] = await Promise.all([
      eventQuery.range(pathname === '/admin' ? 0 : eventPage * pageSize, (pathname === '/admin' ? pageSize : (eventPage + 1) * pageSize) - 1),
      supabase.from('profiles').select('id,full_name,username,created_at').order('created_at', { ascending: false }).limit(500),
      historyQuery.range(historyPage * 25, (historyPage + 1) * 25 - 1),
      supabase.rpc('get_admin_event_overview'),
      supabase.rpc('get_admin_organiser_summary_page', {
        p_limit: pathname === '/admin/organisers' ? 25 : 500,
        p_offset: pathname === '/admin/organisers' ? organizerPage * 25 : 0,
        p_search: pathname === '/admin/organisers' ? organizerSearch.trim() || null : null,
      }),
      (pathname === '/admin' || pathname === '/admin/event-approvals')
        ? supabase.from('event_revisions').select('id,event_id,organizer_id,payload,status,submitted_at,created_at', { count: 'exact' }).eq('status', 'pending_review').order('submitted_at', { ascending: false }).range(pathname === '/admin' ? 0 : revisionPage * 25, pathname === '/admin' ? 7 : (revisionPage + 1) * 25 - 1)
        : Promise.resolve({ data: [], error: null }),
    ])
    const errors = [eventResult.error, profileResult.error, historyResult.error, overviewResult.error, organizerResult.error, revisionResult.error].filter(Boolean)
    if (errors.length) setDataError(errors[0]!.message)
    setEvents((eventResult.data ?? []) as AdminEvent[])
    setRevisions((revisionResult.data ?? []) as EventRevision[])
    setRevisionsTotal(('count' in revisionResult ? revisionResult.count : null) ?? 0)
    setEventTotal(eventResult.count ?? 0)
    setProfiles((profileResult.data ?? []) as AdminProfile[])
    setHistory((historyResult.data ?? []) as ReviewRecord[])
    setHistoryTotal(historyResult.count ?? 0)
    if (overviewResult.data) setCounts(overviewResult.data as OverviewCounts)
    const organizerRows = (organizerResult.data ?? []) as OrganizerSummary[]
    setOrganizers(organizerRows)
    if (organizerRows[0]?.total_count !== undefined) setOrganizerTotal(Number(organizerRows[0].total_count))
    setLoading(false)
  }, [category, dateFrom, dateTo, eventPage, historyAction, historyAdminId, historyEventId, historyOrganizerId, historyPage, isAdmin, locationFilter, organizerFilter, organizerPage, organizerSearch, pathname, revisionPage, search])

  useEffect(() => { const timer = window.setTimeout(() => void load(), 250); return () => window.clearTimeout(timer) }, [load])

  useEffect(() => {
    if (!selected || !supabase) return
    let active = true
    supabase.from('ticket_types').select('id,name,price,currency,capacity,quantity_sold,quantity_reserved,active').eq('event_id', selected.id).order('created_at').then(({ data, error }) => {
      if (!active) return
      setReviewTicketTypes((data ?? []) as ReviewTicketType[])
      setTicketTypeError(error?.message ?? '')
    })
    return () => { active = false }
  }, [selected])

  const profileById = useMemo(() => new Map(profiles.map(profile => [profile.id, profile])), [profiles])
  const filtered = useMemo(() => events.filter(event => {
    const pageStatus = pathname === '/admin/event-approvals' ? 'pending_review'
      : pathname === '/admin/approved-events' ? 'approved'
        : pathname === '/admin/declined-events' ? 'declined' : null
    if (pageStatus && !(pageStatus === 'approved' ? event.status === 'published' && (event.review_status === 'approved' || event.review_status === null) : event.review_status === pageStatus)) return false
    if (pathname === '/admin/organisers') return false
    return true
  }), [events, pathname])

  const decide = async (decision: 'approve' | 'decline' | 'unpublish') => {
    if (!supabase || !selected) return
    if (decision === 'approve' && !selectedRevisionId && selected.status !== 'draft') { setDataError('Cancelled or completed events cannot be approved.'); return }
    if (decision !== 'approve' && !reason.trim()) { setDataError('Enter a reason before declining or unpublishing.'); return }
    const actionLabel = decision === 'approve' ? 'approve and publish' : decision === 'decline' ? 'decline' : 'unpublish'
    if (!window.confirm(`Confirm ${actionLabel} “${selected.title}”? This decision will be recorded in review history.`)) return
    setBusyId(selected.id); setDataError(''); setNotice('')
    const { error } = selectedRevisionId
      ? await supabase.rpc('review_event_revision', { p_revision_id: selectedRevisionId, p_decision: decision === 'unpublish' ? 'decline' : decision, p_reason: reason.trim() || null })
      : await supabase.rpc('review_event_submission', { p_event_id: selected.id, p_decision: decision, p_reason: reason.trim() || null })
    setBusyId('')
    if (error) { setDataError(error.message.includes('awaiting review') ? 'This event has already been reviewed. Refresh the list.' : error.message); return }
    setNotice(selectedRevisionId
      ? decision === 'approve' ? 'Revision approved and published. The reviewed version is now live.' : 'Revision declined. The previously approved version remains live.'
      : decision === 'approve' ? 'Event approved and published.' : decision === 'decline' ? 'Event declined. The organiser can review the reason and resubmit.' : 'Event unpublished and removed from public discovery.')
    setSelected(null); setSelectedRevisionId(null); setReason(''); await load()
  }

  const openRevision = (revision: EventRevision) => {
    const data = revision.payload
    const event = {
      ...data,
      id: revision.event_id,
      organizer_id: revision.organizer_id,
      status: 'published',
      review_status: 'pending_review',
      submitted_at: revision.submitted_at,
      reviewed_at: null,
      reviewed_by: null,
      decline_reason: null,
      created_at: revision.created_at,
      updated_at: revision.created_at,
      title: data.title ?? 'Event revision',
      slug: data.slug ?? '',
      description: data.description ?? '',
      category: data.category ?? '',
      location: data.location ?? '',
      country: data.country ?? '',
      start_date: data.start_date ?? revision.created_at,
      end_date: data.end_date ?? null,
      price: Number(data.price ?? 0),
      currency: data.currency ?? '',
      capacity: data.capacity ?? null,
    } as AdminEvent
    setSelected(event)
    setSelectedRevisionId(revision.id)
    setReason('')
  }

  const signIn = async (event: FormEvent) => {
    event.preventDefault(); setAuthError('')
    if (!supabase) { setAuthError('Supabase is not configured.'); return }
    const { error } = await supabase.auth.signInWithPassword({ email: email.trim(), password })
    if (error) setAuthError(error.message)
  }

  if (!authChecked || checkingRole) return <div className="admin-gate"><span className="admin-spinner"/>Verifying administrator access…</div>
  if (!session?.user) return <div className="admin-gate"><section className="admin-login-card"><NodaraLogo/><span className="admin-kicker">RESTRICTED WORKSPACE</span><h1>Administrator sign in</h1><p>Sign in with the platform owner account to continue.</p><form onSubmit={event => void signIn(event)}><label>Email address<input type="email" autoComplete="username" value={email} onChange={event => setEmail(event.target.value)} required/></label><label>Password<input type="password" autoComplete="current-password" value={password} onChange={event => setPassword(event.target.value)} required/></label>{authError && <div className="admin-alert error" role="alert">{authError}</div>}<button className="admin-primary">Sign in securely</button></form><button className="admin-back" onClick={() => navigate('/')}>Back to NODARA</button></section></div>
  if (!isAdmin) return <div className="admin-gate"><section className="admin-login-card"><NodaraLogo/><span className="admin-kicker">{authError ? 'VERIFICATION ERROR' : 'ACCESS DENIED'}</span><h1>{authError ? 'Administrator access could not be verified' : 'Administrator access required'}</h1><p>{authError || 'Your signed-in account is not authorised to use this workspace.'}</p>{authError && <button className="admin-secondary" onClick={() => void verify(session)}>Try again</button>}<button className="admin-secondary" onClick={() => void supabase?.auth.signOut().then(() => navigate('/'))}>Sign out</button><button className="admin-back" onClick={() => navigate('/')}>Return to discovery</button></section></div>

  const overview = pathname === '/admin' || pathname === '/admin/'
  const organisersRoute = pathname === '/admin/organisers'
  const historyRoute = pathname === '/admin/review-history'
  const pendingCount = counts.pending
  return <div className="admin-shell">
    <header className="admin-topbar"><button className="admin-brand" onClick={() => navigate('/')}><NodaraLogo/><span>ADMIN</span></button><div><span>{session.user.email}</span><button onClick={() => void supabase?.auth.signOut().then(() => navigate('/'))}>Sign out</button></div></header>
    <div className="admin-layout"><aside className="admin-sidebar"><span className="admin-kicker">PLATFORM CONTROL</span>{navItems.map(([href, label]) => <button key={href} className={pathname === href ? 'active' : ''} onClick={() => navigate(href)}>{label}{href === '/admin/event-approvals' && pendingCount > 0 && <b>{pendingCount}</b>}</button>)}<small>Private administrator workspace</small></aside>
      <main className="admin-main"><div className="admin-page-head"><div><span className="admin-kicker">NODARA ADMINISTRATION</span><h1>{overview ? 'Overview' : navItems.find(([href]) => href === pathname)?.[1] ?? 'Event review'}</h1><p>Review submissions and manage event visibility.</p></div><button onClick={() => void load()} disabled={loading}>{loading ? 'Refreshing…' : 'Refresh data'}</button></div>
        {dataError && <div className="admin-alert error" role="alert">{dataError}<button onClick={() => void load()}>Retry</button></div>}{notice && <div className="admin-alert success" role="status">{notice}</div>}
        {(overview || pathname === '/admin/event-approvals') && <section className="admin-panel"><div className="admin-panel-head"><div><span className="admin-kicker">PUBLISHED EVENT CHANGES</span><h2>Revisions awaiting review</h2></div></div>{loading ? <AdminLoading/> : revisions.length ? revisions.map(revision => <EventLine key={revision.id} event={revisionToAdminEvent(revision)} organizer={profileById.get(revision.organizer_id)?.full_name} onOpen={() => openRevision(revision)}/>) : <AdminEmpty>No event revisions are awaiting review.</AdminEmpty>}{pathname === '/admin/event-approvals' && revisionsTotal > 25 && <nav className="admin-pagination" aria-label="Revision review pages"><button disabled={revisionPage===0 || loading} onClick={() => setRevisionPage(value => Math.max(0,value-1))}>Previous</button><span>Page {revisionPage+1} of {Math.ceil(revisionsTotal/25)} · {revisionsTotal} revisions</span><button disabled={(revisionPage+1)*25>=revisionsTotal || loading} onClick={() => setRevisionPage(value => value+1)}>Next</button></nav>}</section>}
        {overview && <><div className="admin-stat-grid"><Stat label="Events submitted" value={counts.events}/><Stat label="Pending approval" value={counts.pending}/><Stat label="Approved" value={counts.approved}/><Stat label="Declined" value={counts.declined}/><Stat label="Unpublished" value={counts.unpublished}/><Stat label="Organisers with events" value={counts.organisers}/></div><section className="admin-panel"><div className="admin-panel-head"><div><span className="admin-kicker">INCOMING</span><h2>Recently submitted events</h2></div><button onClick={() => navigate('/admin/event-approvals')}>Review queue →</button></div>{loading ? <AdminLoading/> : events.filter(event => event.review_status === 'pending_review').slice(0, 8).map(event => <EventLine key={event.id} event={event} organizer={profileById.get(event.organizer_id)?.full_name} onOpen={() => { setSelected(event); setSelectedRevisionId(null); setReason('') }}/>)}{!loading && pendingCount === 0 && <AdminEmpty>No events are awaiting review.</AdminEmpty>}</section><section className="admin-panel"><div className="admin-panel-head"><div><span className="admin-kicker">AUDIT TRAIL</span><h2>Recent administrative activity</h2></div><button onClick={() => navigate('/admin/review-history')}>Full history →</button></div>{history.slice(0, 6).map(item => <HistoryLine key={item.id} item={item} event={events.find(row => row.id === item.event_id)}/>)}</section></>}
        {!overview && !organisersRoute && !historyRoute && <><div className="admin-filter-row"><input aria-label="Search events by title" value={search} onChange={event => { setEventPage(0); setSearch(event.target.value) }} placeholder="Search by event title"/><input aria-label="Filter by location" value={locationFilter} onChange={event => { setEventPage(0); setLocationFilter(event.target.value) }} placeholder="Filter by city or location"/><select aria-label="Filter by category" value={category} onChange={event => { setEventPage(0); setCategory(event.target.value) }}><option value="">All categories</option>{['Technology','Music','Business','Art & Culture','Sports','Gaming','Education','Adventure','Social'].map(value => <option key={value}>{value}</option>)}</select><select aria-label="Filter by organiser" value={organizerFilter} onChange={event => { setEventPage(0); setOrganizerFilter(event.target.value) }}><option value="">All organisers</option>{organizers.map(item => <option key={item.organizer_id} value={item.organizer_id}>{item.full_name || item.username || item.organizer_id}</option>)}</select><label>From<input aria-label="Filter from event date" type="date" value={dateFrom} onChange={event => { setEventPage(0); setDateFrom(event.target.value) }}/></label><label>To<input aria-label="Filter to event date" type="date" value={dateTo} onChange={event => { setEventPage(0); setDateTo(event.target.value) }}/></label><button onClick={() => { setEventPage(0); setSearch(''); setLocationFilter(''); setCategory(''); setOrganizerFilter(''); setDateFrom(''); setDateTo('') }}>Clear filters</button></div><section className="admin-panel">{loading ? <AdminLoading/> : filtered.length ? filtered.map(event => <EventLine key={event.id} event={event} organizer={profileById.get(event.organizer_id)?.full_name} onOpen={() => { setSelected(event); setReason('') }}/>) : <AdminEmpty>No events match this view.</AdminEmpty>}</section>{eventTotal > 25 && <nav className="admin-pagination" aria-label="Event review pages"><button disabled={eventPage === 0 || loading} onClick={() => setEventPage(value => Math.max(0, value - 1))}>Previous</button><span>Page {eventPage + 1} of {Math.ceil(eventTotal / 25)} · {eventTotal} events</span><button disabled={(eventPage + 1) * 25 >= eventTotal || loading} onClick={() => setEventPage(value => value + 1)}>Next</button></nav>}</>}
        {organisersRoute && <section className="admin-panel">{organizerFilter ? <><div className="admin-panel-head"><div><span className="admin-kicker">ORGANISER HISTORY</span><h2>{organizers.find(item => item.organizer_id === organizerFilter)?.full_name || organizers.find(item => item.organizer_id === organizerFilter)?.username || 'Organiser'}</h2></div><button onClick={() => { setOrganizerFilter(''); setEventPage(0) }}>← All organisers</button></div>{loading ? <AdminLoading/> : events.length ? events.map(event => <EventLine key={event.id} event={event} organizer={profileById.get(event.organizer_id)?.full_name} onOpen={() => { setSelected(event); setSelectedRevisionId(null); setReason('') }}/>) : <AdminEmpty>No events have been submitted by this organiser.</AdminEmpty>}{eventTotal > 25 && <nav className="admin-pagination" aria-label="Organiser event pages"><button disabled={eventPage === 0 || loading} onClick={() => setEventPage(value => Math.max(0, value - 1))}>Previous</button><span>Page {eventPage + 1} of {Math.ceil(eventTotal / 25)}</span><button disabled={(eventPage + 1) * 25 >= eventTotal || loading} onClick={() => setEventPage(value => value + 1)}>Next</button></nav>}</> : <><label className="admin-organiser-search">Search organisers<input aria-label="Search organisers by name or username" value={organizerSearch} onChange={event => { setOrganizerPage(0); setOrganizerSearch(event.target.value) }} placeholder="Name or username"/></label>{loading ? <AdminLoading/> : organizers.length ? organizers.map(item => <article className="admin-organizer-row" key={item.organizer_id}><div><strong>{item.full_name || item.username || 'NODARA organiser'}</strong><small>{item.submitted_events} submitted · {item.approved_events} approved · {item.declined_events} declined</small><small>Account created {dateText(item.created_at)}</small></div><button onClick={() => { setEventPage(0); setOrganizerFilter(item.organizer_id) }}>View event history</button></article>) : <AdminEmpty>No organisers match this search.</AdminEmpty>}{organizerTotal > 25 && <nav className="admin-pagination" aria-label="Organiser pages"><button disabled={organizerPage === 0 || loading} onClick={() => setOrganizerPage(value => Math.max(0, value - 1))}>Previous</button><span>Page {organizerPage + 1} of {Math.ceil(organizerTotal / 25)} · {organizerTotal} organisers</span><button disabled={(organizerPage + 1) * 25 >= organizerTotal || loading} onClick={() => setOrganizerPage(value => value + 1)}>Next</button></nav>}</>}</section>}
        {historyRoute && <><div className="admin-filter-row"><input aria-label="Filter history by event ID" value={historyEventId} onChange={event => { setHistoryPage(0); setHistoryEventId(event.target.value) }} placeholder="Event UUID"/><input aria-label="Filter history by organiser ID" value={historyOrganizerId} onChange={event => { setHistoryPage(0); setHistoryOrganizerId(event.target.value) }} placeholder="Organiser UUID"/><input aria-label="Filter history by administrator ID" value={historyAdminId} onChange={event => { setHistoryPage(0); setHistoryAdminId(event.target.value) }} placeholder="Administrator UUID"/><select aria-label="Filter history by decision" value={historyAction} onChange={event => { setHistoryPage(0); setHistoryAction(event.target.value) }}><option value="">All decisions</option>{['submitted','resubmitted','approved','declined','unpublished'].map(action => <option value={action} key={action}>{action}</option>)}</select><label>From<input type="date" aria-label="Filter history from date" value={dateFrom} onChange={event => { setHistoryPage(0); setDateFrom(event.target.value) }}/></label><label>To<input type="date" aria-label="Filter history to date" value={dateTo} onChange={event => { setHistoryPage(0); setDateTo(event.target.value) }}/></label><button onClick={() => { setHistoryPage(0); setHistoryEventId(''); setHistoryOrganizerId(''); setHistoryAdminId(''); setHistoryAction(''); setDateFrom(''); setDateTo('') }}>Clear filters</button></div><section className="admin-panel">{loading ? <AdminLoading/> : history.length ? history.map(item => <HistoryLine key={item.id} item={item} event={events.find(row => row.id === item.event_id)}/>) : <AdminEmpty>No review activity matches these filters.</AdminEmpty>}</section>{historyTotal > 25 && <nav className="admin-pagination" aria-label="Review history pages"><button disabled={historyPage === 0 || loading} onClick={() => setHistoryPage(value => Math.max(0, value - 1))}>Previous</button><span>Page {historyPage + 1} of {Math.ceil(historyTotal / 25)} · {historyTotal} records</span><button disabled={(historyPage + 1) * 25 >= historyTotal || loading} onClick={() => setHistoryPage(value => value + 1)}>Next</button></nav>}</>}
      </main>
    </div>
    {selected && <div className="admin-modal-backdrop" role="presentation" onMouseDown={event => { if (event.target === event.currentTarget) { setSelected(null); setSelectedRevisionId(null); setReason('') } }}><section className="admin-review-modal" role="dialog" aria-modal="true" aria-labelledby="admin-review-title"><button className="admin-modal-close" onClick={() => { setSelected(null); setSelectedRevisionId(null) }} aria-label="Close review">×</button><span className="admin-kicker">EVENT SUBMISSION · {reviewTitle(selected).toUpperCase()}</span><h2 id="admin-review-title">{selected.title}</h2>{selected.cover_image && <img src={selected.cover_image} alt="Event cover"/>}<p className="admin-review-summary">{selected.short_description}</p><p className="admin-review-description">{selected.description}</p><div className="admin-detail-grid"><Detail label="Organiser" value={profileById.get(selected.organizer_id)?.full_name ?? selected.organizer_id}/><Detail label="Category" value={selected.category}/><Detail label="Date" value={dateText(selected.start_date)}/><Detail label="End" value={dateText(selected.end_date)}/><Detail label="Venue" value={selected.venue || 'Not provided'}/><Detail label="Location" value={`${selected.location}, ${selected.country}`}/><Detail label="Address" value={selected.address || 'Not provided'}/><Detail label="Price" value={selected.price === 0 ? 'Free' : `${selected.currency} ${selected.price}`}/><Detail label="Submitted" value={dateText(selected.submitted_at ?? selected.created_at)}/></div><button className="admin-history-link" onClick={() => { setHistoryEventId(selected.id); setHistoryPage(0); setSelected(null); setSelectedRevisionId(null); navigate('/admin/review-history') }}>View previous review decisions</button><section className="admin-ticket-types"><h3>Ticket types</h3>{ticketTypeError ? <p className="admin-alert error">Ticket types could not be loaded: {ticketTypeError}</p> : reviewTicketTypes.length ? reviewTicketTypes.map(type => <div key={type.id}><strong>{type.name}</strong><span>{type.price === 0 ? 'Free' : `${type.currency} ${Number(type.price).toFixed(2)}`}</span><small>{type.capacity === null ? 'Unlimited capacity' : `${type.quantity_sold} sold · ${type.quantity_reserved} reserved · ${type.capacity} capacity`}{!type.active ? ' · inactive' : ''}</small></div>) : <p>No ticket types have been configured.</p>}</section><div className="admin-external-links">{selected.source_url && <a href={selected.source_url} target="_blank" rel="noopener noreferrer">Inspect source page ↗</a>}{selected.registration_url && <a href={selected.registration_url} target="_blank" rel="noopener noreferrer">Registration page ↗</a>}</div><label className="admin-reason-label">Decision reason<textarea value={reason} onChange={event => setReason(event.target.value)} maxLength={2000} placeholder="Required for decline or unpublishing"/></label><div className="admin-modal-actions">{selected.review_status === 'pending_review' && <><button className="admin-danger" disabled={!!busyId} onClick={() => void decide('decline')}>{busyId ? 'Saving…' : 'Decline submission'}</button><button className="admin-primary" disabled={!!busyId} onClick={() => void decide('approve')}>{busyId ? 'Saving…' : 'Approve and publish'}</button></>}{selected.status === 'published' && !selectedRevisionId && <button className="admin-danger" disabled={!!busyId} onClick={() => void decide('unpublish')}>{busyId ? 'Saving…' : 'Unpublish event'}</button>}</div></section></div>}
  </div>
}

function revisionToAdminEvent(revision: EventRevision): AdminEvent {
  const data = revision.payload
  return {
    ...data,
    id: revision.event_id,
    organizer_id: revision.organizer_id,
    status: 'published',
    review_status: 'pending_review',
    submitted_at: revision.submitted_at,
    reviewed_at: null,
    reviewed_by: null,
    decline_reason: null,
    created_at: revision.created_at,
    updated_at: revision.created_at,
    title: data.title ?? 'Event revision',
    slug: data.slug ?? '',
    description: data.description ?? '',
    category: data.category ?? '',
    location: data.location ?? '',
    country: data.country ?? '',
    start_date: data.start_date ?? revision.created_at,
    end_date: data.end_date ?? null,
    price: Number(data.price ?? 0),
    currency: data.currency ?? '',
    capacity: data.capacity ?? null,
  } as AdminEvent
}

function Stat({ label, value }: { label: string; value: number }) { return <article className="admin-stat"><span>{label}</span><strong>{value}</strong></article> }
function Detail({ label, value }: { label: string; value: string }) { return <div><small>{label}</small><strong>{value}</strong></div> }
function EventLine({ event, organizer, onOpen }: { event: AdminEvent; organizer?: string | null; onOpen: () => void }) { return <article className="admin-event-line"><div className="admin-event-thumb">{event.cover_image && <img src={event.cover_image} alt=""/>}</div><div className="admin-event-copy"><strong>{event.title}</strong><span>{event.category} · {event.location}, {event.country}</span><small>{organizer || 'Organiser'} · Submitted {dateText(event.submitted_at ?? event.created_at)} · Event {dateText(event.start_date)}</small></div><span className={`admin-status status-${event.review_status ?? 'draft'}`}>{reviewTitle(event)}</span><button onClick={onOpen}>Inspect</button></article> }
function HistoryLine({ item, event }: { item: ReviewRecord; event?: AdminEvent }) { return <article className="admin-history-line"><span className="admin-history-dot"/><div><strong>{item.action.replace('_', ' ') } · {event?.title ?? 'Event record'}</strong><small>{dateText(item.created_at)} · Event {item.event_id} · Organiser {item.organizer_id}{item.admin_id ? ` · Admin ${item.admin_id}` : ''}</small>{item.reason && <p>{item.reason}</p>}</div></article> }
function AdminLoading() { return <div className="admin-loading" role="status">Loading administrator data…</div> }
function AdminEmpty({ children }: { children: ReactNode }) { return <div className="admin-empty">{children}</div> }
