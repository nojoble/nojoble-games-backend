import { createClient } from 'npm:@supabase/supabase-js@2'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
}

Deno.serve(async (request) => {
  if (request.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })
  if (request.method !== 'POST') return json({ error: 'Method not allowed' }, 405)

  const supabaseUrl = Deno.env.get('SUPABASE_URL')
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')
  const appUrl = Deno.env.get('BACKGAMMON_APP_URL')?.replace(/\/$/, '')

  if (!supabaseUrl || !serviceRoleKey || !appUrl) {
    console.error('Missing required Edge Function configuration')
    return json({ error: 'Invitation service is not configured' }, 500)
  }

  const authorization = request.headers.get('Authorization')
  if (!authorization) return json({ error: 'Authentication required' }, 401)

  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  })
  const callerClient = createClient(supabaseUrl, serviceRoleKey, {
    global: { headers: { Authorization: authorization } },
    auth: { autoRefreshToken: false, persistSession: false },
  })

  const { data: callerData, error: callerError } = await callerClient.auth.getUser()
  const callerId = callerData.user?.id
  if (callerError || !callerId) return json({ error: 'Invalid signed-in user' }, 401)

  let payload: {
    groupId?: string
    email?: string
    displayName?: string
    role?: 'admin' | 'player'
    guestPlayerId?: string | null
  }

  try {
    payload = await request.json()
  } catch {
    return json({ error: 'Invalid JSON request' }, 400)
  }

  const groupId = payload.groupId?.trim()
  const email = payload.email?.trim().toLowerCase()
  const displayName = payload.displayName?.trim()
  const role = payload.role ?? 'player'
  const guestPlayerId = payload.guestPlayerId?.trim() || null

  if (!groupId || !email || !displayName) {
    return json({ error: 'Group, email and display name are required' }, 400)
  }
  if (!/^\S+@\S+\.\S+$/.test(email)) return json({ error: 'Enter a valid email address' }, 400)
  if (displayName.length > 80) return json({ error: 'Display name must be 80 characters or fewer' }, 400)
  if (!['admin', 'player'].includes(role)) return json({ error: 'Invalid group role' }, 400)

  const [{ data: membership }, { data: permission }] = await Promise.all([
    admin
      .from('group_members')
      .select('role, status')
      .eq('group_id', groupId)
      .eq('profile_id', callerId)
      .maybeSingle(),
    admin
      .from('app_user_permissions')
      .select('is_global_admin')
      .eq('user_id', callerId)
      .maybeSingle(),
  ])

  const authorised = permission?.is_global_admin === true ||
    (membership?.role === 'admin' && membership?.status === 'active')
  if (!authorised) return json({ error: 'Group administrator permission required' }, 403)

  let guest: { id: string; display_name: string; player_type: string; auth_user_id: string | null } | null = null
  if (guestPlayerId) {
    const { data, error } = await admin
      .from('players')
      .select('id, display_name, player_type, auth_user_id')
      .eq('id', guestPlayerId)
      .eq('group_id', groupId)
      .maybeSingle()

    if (error || !data) return json({ error: 'Selected guest was not found in this group' }, 400)
    if (data.player_type !== 'guest' || data.auth_user_id) {
      return json({ error: 'Selected player is not an unlinked guest' }, 400)
    }
    guest = data
  }

  const { data: inviteData, error: inviteError } = await admin.auth.admin.inviteUserByEmail(email, {
    redirectTo: appUrl,
    data: { display_name: displayName, app: 'backgammon', group_id: groupId },
  })

  const invitedUser = inviteData.user
  if (inviteError || !invitedUser) {
    console.error('Auth invitation failed', inviteError)
    return json({ error: inviteError?.message ?? 'Invitation could not be created' }, 400)
  }

  let setupError: unknown = null
  try {
    const { error: profileError } = await admin.from('profiles').upsert({
      id: invitedUser.id,
      display_name: displayName,
      updated_at: new Date().toISOString(),
    })
    if (profileError) throw profileError

    const { error: membershipError } = await admin.from('group_members').upsert({
      group_id: groupId,
      profile_id: invitedUser.id,
      role,
      status: 'active',
    })
    if (membershipError) throw membershipError

    if (guest) {
      const { error: guestError } = await admin
        .from('players')
        .update({
          display_name: displayName,
          auth_user_id: invitedUser.id,
          player_type: 'registered',
          is_active: true,
          updated_at: new Date().toISOString(),
        })
        .eq('id', guest.id)
        .eq('group_id', groupId)
      if (guestError) throw guestError
    } else {
      const { error: playerError } = await admin.from('players').insert({
        group_id: groupId,
        display_name: displayName,
        auth_user_id: invitedUser.id,
        player_type: 'registered',
        is_active: true,
        created_by: callerId,
      })
      if (playerError) throw playerError
    }
  } catch (error) {
    setupError = error
  }

  if (setupError) {
    console.error('Invitation database setup failed', setupError)
    const { error: cleanupError } = await admin.auth.admin.deleteUser(invitedUser.id)
    if (cleanupError) console.error('Invitation cleanup failed', cleanupError)
    return json({ error: 'Unable to finish invitation setup' }, 500)
  }

  return json({
    invited: true,
    userId: invitedUser.id,
    playerId: guest?.id ?? null,
    linkedGuest: Boolean(guest),
  })
})
