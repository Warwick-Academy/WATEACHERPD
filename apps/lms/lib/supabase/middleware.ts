import { createServerClient } from '@supabase/ssr'
import { NextResponse, type NextRequest } from 'next/server'
import { isAccessDenied } from '@/lib/console-access'

/** Signs the person out here and says why. The session cookies must be cleared, or the login page sends them back. */
async function refuseAccess(
  request: NextRequest,
  supabase: ReturnType<typeof createServerClient>,
  currentResponse: () => NextResponse
) {
  const path = request.nextUrl.pathname
  if (path.startsWith('/api')) {
    return NextResponse.json({ error: 'You do not have access to this app.' }, { status: 403 })
  }
  await supabase.auth.signOut({ scope: 'local' })
  const url = request.nextUrl.clone()
  url.pathname = '/auth/learner/login'
  url.search = '?error=access'
  const response = NextResponse.redirect(url)
  currentResponse().cookies.getAll().forEach((cookie) => response.cookies.set(cookie))
  return response
}

export async function updateSession(request: NextRequest) {
  // Check if Supabase is configured
  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL
  const supabaseAnonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY

  if (!supabaseUrl || !supabaseAnonKey) {
    // If Supabase is not configured, just return next response
    return NextResponse.next({ request })
  }

  let supabaseResponse = NextResponse.next({
    request,
  })

  const supabase = createServerClient(
    supabaseUrl,
    supabaseAnonKey,
    {
      cookies: {
        getAll() {
          return request.cookies.getAll()
        },
        setAll(cookiesToSet) {
          cookiesToSet.forEach(({ name, value, options }) => request.cookies.set(name, value))
          supabaseResponse = NextResponse.next({
            request,
          })
          cookiesToSet.forEach(({ name, value, options }) =>
            supabaseResponse.cookies.set(name, value, options)
          )
        },
      },
    }
  )

  // IMPORTANT: Avoid writing any logic between createServerClient and
  // supabase.auth.getUser(). A simple mistake could make it very hard to debug
  // issues with users being randomly logged out.

  const {
    data: { user },
  } = await supabase.auth.getUser()

  // Public paths that don't require authentication
  const publicPaths = ['/auth', '/forgot-password']
  const isPublicPath = publicPaths.some(path => request.nextUrl.pathname.startsWith(path))

  // NO ACTIVE SESSION: Redirect to login if accessing protected routes
  if (
    !user &&
    !isPublicPath &&
    !request.nextUrl.pathname.startsWith('/api')
  ) {
    // No active session - redirect to appropriate login page based on route
    const url = request.nextUrl.clone()
    
    // Everyone signs in with Microsoft. /auth/admin/login stays as the emergency way in and is not linked.
    url.pathname = '/auth/learner/login'

    return NextResponse.redirect(url)
  }

  // ACTIVE SESSION EXISTS: Allow access to protected routes (with user type checks)
  if (user) {
    // Get user type from profile
    // Try to use service role client to bypass RLS if available
    let profile: { user_type: string | null; is_active: boolean } | null = null
    let accessDenied = false
    try {
      // First try with regular client
      const { data, error } = await supabase
        .from('profiles')
        .select('user_type, is_active')
        .eq('id', user.id)
        .single()
      
      if (isAccessDenied(error)) {
        accessDenied = true
      } else if (!error && data) {
        profile = data
      } else {
        // If RLS blocks, try with service role client (only if available)
        try {
          const { createServiceRoleClient } = await import('@/lib/supabase/server')
          const serviceClient = createServiceRoleClient()
          const { data: serviceData } = await serviceClient
            .from('profiles')
            .select('user_type, is_active')
            .eq('id', user.id)
            .single()
          
          if (serviceData) {
            profile = serviceData
          }
        } catch (serviceError: any) {
          // Service role not available or failed, continue with regular client result
          // This is expected if service role key is not set
        }
      }
    } catch (error) {
      console.error('Error fetching profile in middleware:', error)
    }

    if (accessDenied || profile?.is_active === false) {
      return refuseAccess(request, supabase, () => supabaseResponse)
    }

    // Determine user type - default to 'user' only if profile fetch completely failed
    // If profile exists but user_type is null/undefined, still default to 'user'
    const userType = profile?.user_type || 'user'
    const url = request.nextUrl.clone()

    // Debug logging (remove in production if needed)
    if (process.env.NODE_ENV === 'development') {
      console.log('Middleware user type check:', {
        userId: user.id,
        userType,
        profileExists: !!profile,
        pathname: request.nextUrl.pathname,
      })
    }

    // Confirmation links must remain usable even when another account is signed in.
    if (request.nextUrl.pathname === '/auth/confirm') {
      return supabaseResponse
    }

    if (request.nextUrl.pathname === '/') {
      url.pathname = '/pd'
      return NextResponse.redirect(url)
    }

    // If trying to access auth pages, redirect to appropriate dashboard
    if (request.nextUrl.pathname.startsWith('/auth')) {
      // Already signed in: go to the dashboard
      url.pathname = '/pd'
      return NextResponse.redirect(url)
    }

    // Protect admin routes - only admins can access
    if (request.nextUrl.pathname.startsWith('/admin') && userType !== 'admin') {
      url.pathname = '/pd'
      return NextResponse.redirect(url)
    }

    if (request.nextUrl.pathname.startsWith('/pd/admin') &&
        userType !== 'admin' &&
        !(userType === 'leadership' && request.nextUrl.pathname.startsWith('/pd/admin/reports'))) {
      url.pathname = '/pd'
      return NextResponse.redirect(url)
    }

    if (request.nextUrl.pathname.startsWith('/pd')) {
      return supabaseResponse
    }

    // Protect learner routes - only learners can access (admins can also access learner routes if needed)
    // For now, we allow both admins and learners to access learner routes
    // If you want to restrict admins from learner routes, uncomment below:
    // if (request.nextUrl.pathname.startsWith('/learner') && userType === 'admin') {
    //   url.pathname = '/admin/dashboard'
    //   return NextResponse.redirect(url)
    // }

    // If we reach here, user has active session and proper permissions
    // Allow access to the protected route by returning supabaseResponse
  }

  // IMPORTANT: You *must* return the supabaseResponse object as it is. If you're
  // creating a new response object with NextResponse.next() make sure to:
  // 1. Pass the request in it, like so:
  //    const myNewResponse = NextResponse.next({ request })
  // 2. Copy over the cookies, like so:
  //    myNewResponse.cookies.setAll(supabaseResponse.cookies.getAll())
  // 3. Change the myNewResponse object to fit your needs, but avoid changing
  //    the cookies!
  // 4. Finally:
  //    return myNewResponse
  // If this is not done, you may be causing the browser and server to go out
  // of sync and terminate the user's session prematurely.

  return supabaseResponse
}

