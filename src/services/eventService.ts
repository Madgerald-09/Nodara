import type { EventRow, EventView } from '../types/database'
import { supabase } from '../lib/supabase'
import { eventSearchFilter } from './searchUtils'
import { getDiscoverySort, type DiscoveryPrice, type DiscoverySort } from './searchUtils'
import { EVENT_IMAGE_FALLBACK, resolveEventImage } from './eventImages'

export type EventFilters = {
  query?: string
  category?: string
  country?: string
  location?: string
  currency?: string
  dateFrom?: string
  dateTo?: string
  price?: DiscoveryPrice
  sort?: DiscoverySort
  page?: number
  pageSize?: number
}
export type EventStatus = EventRow['status']
export type EventWriteInput = Pick<EventRow,
  'title' | 'short_description' | 'description' | 'category' | 'cover_image' | 'location' | 'address' | 'venue' | 'country' |
  'start_date' | 'end_date' | 'price' | 'currency' | 'capacity' | 'status'
> & Pick<EventRow, 'source_url' | 'registration_url'>

type EventMutationResult = { event: EventRow | null; error: string | null }

async function requireUserId() {
  if (!supabase) return { userId: null, error: 'Supabase is not configured.' }
  const { data, error } = await supabase.auth.getUser()
  if (error) return { userId: null, error: error.message }
  if (!data.user) return { userId: null, error: 'Sign in to manage events.' }
  return { userId: data.user.id, error: null }
}

export async function createEvent(input: EventWriteInput): Promise<EventMutationResult> {
  if (!supabase) return { event: null, error: 'Supabase is not configured.' }
  const { userId, error: authError } = await requireUserId()
  if (!userId) return { event: null, error: authError }
  const slugBase = input.title.toLowerCase().normalize('NFKD').replace(/[\u0300-\u036f]/g, '').replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 72) || 'experience'
  const shouldSubmit = input.status === 'published'
  const payload = { ...input, status: shouldSubmit ? 'draft' as const : input.status, organizer_id: userId, slug: `${slugBase}-${crypto.randomUUID().slice(0, 8)}` }
  const { data, error } = await supabase.from('events').insert(payload).select('*').single()
  if (error || !data) return { event: null, error: error?.message ?? 'Event could not be saved.' }
  if (!shouldSubmit) return { event: data as EventRow, error: null }
  const { data: submitted, error: submitError } = await supabase.rpc('submit_event_for_review', { p_event_id: data.id, p_resubmission: false })
  return { event: (submitted as EventRow | null) ?? data as EventRow, error: submitError?.message ?? null }
}

export async function updateEvent(eventId: string, updates: Partial<EventWriteInput>, options: { submitForReview?: boolean } = {}): Promise<EventMutationResult> {
  if (!supabase) return { event: null, error: 'Supabase is not configured.' }
  const { userId, error: authError } = await requireUserId()
  if (!userId) return { event: null, error: authError }
  const shouldSubmit = options.submitForReview ?? updates.status === 'published'
  const { data: current, error: currentError } = await supabase.from('events').select('*').eq('id', eventId).eq('organizer_id', userId).maybeSingle()
  if (currentError || !current) return { event: null, error: currentError?.message ?? 'Event not found or you do not have permission to manage it.' }
  if (current.review_status === 'pending_review') return { event: null, error: 'This event is already awaiting administrator review.' }
  const resubmission = current.review_status === 'declined'
  if (current.status === 'published' && updates.status !== 'cancelled'
    && (current.review_status === 'approved' || current.review_status === null)) {
    const payload = { ...updates }
    delete payload.status
    const { error: revisionError } = await supabase.rpc('save_event_revision', {
      p_event_id: eventId,
      p_payload: payload,
      p_submit: shouldSubmit,
    })
    if (revisionError) return { event: null, error: revisionError.message }
    return { event: current as EventRow, error: null }
  }
  const contentUpdates = { ...updates }
  delete contentUpdates.status
  const { data, error } = await supabase.from('events').update(shouldSubmit ? contentUpdates : updates).eq('id', eventId).eq('organizer_id', userId).select('*').maybeSingle()
  if (error) return { event: null, error: error.message }
  if (!data) return { event: null, error: 'Event not found or you do not have permission to manage it.' }
  if (!shouldSubmit) return { event: data as EventRow, error: null }
  const { data: submitted, error: submitError } = await supabase.rpc('submit_event_for_review', { p_event_id: eventId, p_resubmission: resubmission })
  return { event: (submitted as EventRow | null) ?? data as EventRow, error: submitError?.message ?? null }
}

const ORGANISER_EVENT_PAGE_SIZE = 25
export async function getMyEventPage(page: number, status: EventStatus | 'all') {
  if (!supabase) return { events: [] as EventRow[], total: 0, error: 'Supabase is not configured.' }
  const { userId, error: authError } = await requireUserId()
  if (!userId) return { events: [] as EventRow[], total: 0, error: authError }
  const safePage = Math.max(0, Math.floor(page))
  const from = safePage * ORGANISER_EVENT_PAGE_SIZE
  let query = supabase.from('events').select('*', { count: 'exact' }).eq('organizer_id', userId)
  if (status !== 'all') query = query.eq('status', status)
  const { data, count, error } = await query.order('created_at', { ascending: false }).range(from, from + ORGANISER_EVENT_PAGE_SIZE - 1)
  return { events: (data ?? []) as EventRow[], total: count ?? 0, error: error?.message ?? null }
}

export async function getMyEventDashboard() {
  if (!supabase) return { events: [] as EventRow[], counts: null, error: 'Supabase is not configured.' }
  const { userId, error: authError } = await requireUserId()
  if (!userId) return { events: [] as EventRow[], counts: null, error: authError }
  const countQuery = (status?: EventStatus) => {
    let query = supabase!.from('events').select('id', { count: 'exact', head: true }).eq('organizer_id', userId!)
    if (status) query = query.eq('status', status)
    return query
  }
  const [all, published, draft, cancelled, pendingReview, declined, recent] = await Promise.all([
    countQuery(), countQuery('published'), countQuery('draft').is('review_status', null), countQuery('cancelled'),
    supabase.from('events').select('id', { count: 'exact', head: true }).eq('organizer_id', userId).eq('review_status', 'pending_review'),
    supabase.from('events').select('id', { count: 'exact', head: true }).eq('organizer_id', userId).eq('review_status', 'declined'),
    supabase.from('events').select('*').eq('organizer_id', userId).order('created_at', { ascending: false }).limit(5),
  ])
  const failure = [all, published, draft, cancelled, pendingReview, declined, recent].find(result => result.error)?.error
  return {
    events: (recent.data ?? []) as EventRow[],
    counts: failure ? null : { total: all.count ?? 0, published: published.count ?? 0, draft: draft.count ?? 0, cancelled: cancelled.count ?? 0, pendingReview: pendingReview.count ?? 0, declined: declined.count ?? 0 },
    error: failure?.message ?? null,
  }
}

export async function getEventById(eventId: string): Promise<EventMutationResult> {
  if (!supabase) return { event: null, error: 'Supabase is not configured.' }
  const { userId, error: authError } = await requireUserId()
  if (!userId) return { event: null, error: authError }
  const { data, error } = await supabase.from('events').select('*').eq('id', eventId).eq('organizer_id', userId).maybeSingle()
  if (error) return { event: null, error: error.message }
  if (!data) return { event: null, error: 'Event not found or you do not have permission to view it.' }
  return { event: data as EventRow, error: null }
}

export async function getEventEditorData(eventId: string): Promise<EventMutationResult> {
  const result = await getEventById(eventId)
  if (!supabase || result.error || !result.event) return result
  const event = result.event
  if (event.status !== 'published' || (event.review_status !== 'approved' && event.review_status !== null)) return result
  const { data, error } = await supabase.from('event_revisions').select('payload,status').eq('event_id', eventId)
    .in('status', ['draft','declined']).order('created_at', { ascending: false }).limit(1).maybeSingle()
  if (error) return { event, error: error.message }
  return data ? { event: { ...event, ...(data.payload as Partial<EventRow>) }, error: null } : result
}

export async function publishEvent(eventId: string) {
  if (!supabase) return { event: null, error: 'Supabase is not configured.' }
  const { userId, error } = await requireUserId()
  if (!userId) return { event: null, error }
  const { data, error: submitError } = await supabase.rpc('submit_event_for_review', { p_event_id: eventId, p_resubmission: false })
  return { event: data as EventRow | null, error: submitError?.message ?? null }
}

export async function resubmitDeclinedEvent(eventId: string) {
  if (!supabase) return { event: null, error: 'Supabase is not configured.' }
  const { userId, error } = await requireUserId()
  if (!userId) return { event: null, error }
  const { data, error: submitError } = await supabase.rpc('submit_event_for_review', { p_event_id: eventId, p_resubmission: true })
  return { event: data as EventRow | null, error: submitError?.message ?? null }
}

export async function cancelEvent(eventId: string) {
  return updateEvent(eventId, { status: 'cancelled' })
}

export async function fetchEvents(filters: EventFilters = {}, signal?: AbortSignal) {
  if (!supabase) return { events: [] as EventView[], count: 0, error: new Error('Supabase is not configured.') }
  const sort = getDiscoverySort(filters.sort ?? 'recommended')
  let request = supabase.from('events').select('*', { count: 'exact' }).eq('status', 'published')
  if (filters.category && filters.category !== 'All' && filters.category !== 'Any category') request = request.eq('category', filters.category)
  if (filters.country?.trim()) request = request.ilike('country', `%${filters.country.trim()}%`)
  if (filters.location?.trim() && filters.location !== 'Anywhere') request = request.ilike('location', `%${filters.location.trim()}%`)
  if (filters.currency && /^[A-Z]{3}$/.test(filters.currency)) request = request.eq('currency', filters.currency)
  if (filters.dateFrom) request = request.gte('start_date', `${filters.dateFrom}T00:00:00.000Z`)
  if (filters.dateTo) {
    const upperBound = new Date(`${filters.dateTo}T00:00:00.000Z`)
    upperBound.setUTCDate(upperBound.getUTCDate() + 1)
    request = request.lt('start_date', upperBound.toISOString())
  }
  if (filters.price === 'free') request = request.eq('price', 0)
  if (filters.price === 'paid') request = request.gt('price', 0)
  if (filters.sort === 'upcoming') request = request.gte('start_date', new Date().toISOString())
  if (filters.query?.trim()) {
    const searchFilter = eventSearchFilter(filters.query)
    if (searchFilter) request = request.or(searchFilter)
  }
  request = request.order(sort.column, { ascending: sort.ascending })
  if (filters.sort === 'price') request = request.order('start_date', { ascending: true })
  if (signal) request = request.abortSignal(signal)
  const pageSize = Math.min(48, Math.max(1, filters.pageSize ?? 48))
  const page = Math.max(1, filters.page ?? 1)
  const { data, error, count } = await request.range((page - 1) * pageSize, page * pageSize - 1)
  return { events: (data ?? []).map(mapEvent), count: count ?? 0, error }
}

export async function fetchEventById(id: string) {
  if (!supabase) return { event: null, error: new Error('Supabase is not configured.') }
  const { data, error } = await supabase.from('events').select('*').eq('id', id).eq('status', 'published').maybeSingle()
  return { event: data ? mapEvent(data) : null, error }
}

export async function fetchPublishedEventBySlug(slug: string) {
  if (!supabase) return { event: null as EventView | null, error: new Error('Supabase is not configured.') }
  const { data, error } = await supabase.from('events').select('*')
    .eq('slug', slug).eq('status', 'published').maybeSingle()
  return { event: data ? mapEvent(data as EventRow) : null, error }
}

export async function fetchSavedEventIds(userId: string) {
  if (!supabase) return { ids: [] as string[], error: new Error('Supabase is not configured.') }
  const { data, error } = await supabase.from('saved_events').select('event_id').eq('user_id', userId)
  return { ids: (data ?? []).map(row => row.event_id), error }
}

export async function setSavedEvent(userId: string, eventId: string, save: boolean) {
  if (!supabase) return { error: new Error('Supabase is not configured.') }
  const result = save
    ? await supabase.from('saved_events').insert({ user_id: userId, event_id: eventId })
    : await supabase.from('saved_events').delete().eq('user_id', userId).eq('event_id', eventId)
  return { error: result.error }
}

export function mapEvent(row: EventRow): EventView {
  const date = new Date(row.start_date)
  const dateLabel = date.toLocaleDateString('en', { month: 'short', day: '2-digit' }).toUpperCase()
  const timeLabel = date.toLocaleTimeString('en', { hour: 'numeric', minute: '2-digit' }).toUpperCase()
  const coverImage = resolveEventImage(row)
  return {
    id: row.id,
    slug: row.slug,
    title: row.title,
    shortDescription: row.short_description ?? '',
    category: row.category,
    date: `${dateLabel} · ${timeLabel}`,
    city: row.location,
    country: row.country,
    price: row.price === 0 ? 'Free' : `From ${new Intl.NumberFormat('en', { style: 'currency', currency: row.currency }).format(row.price)}`,
    image: coverImage ?? EVENT_IMAGE_FALLBACK,
    coverImage,
    tag: row.category.toUpperCase(),
    description: row.description,
    address: row.address ?? '',
    amount: Number(row.price),
    currency: row.currency,
    status: row.status,
    startDate: row.start_date,
    createdAt: row.created_at,
    endDate: row.end_date,
    venue: row.venue,
    sourceUrl: row.source_url ?? null,
    registrationUrl: row.registration_url ?? null,
  }
}
