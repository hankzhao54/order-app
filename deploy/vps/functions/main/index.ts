// =============================================================================
// Edge Functions 主路由（main service）
// -----------------------------------------------------------------------------
// supabase/edge-runtime 以 `start --main-service /home/deno/functions/main`
// 启动，所有进来的请求先到这里。URL 第一段即函数名（经 Caddy 剥掉 /functions/v1
// 前缀后，形如 /admin-create-user），据此在 /home/deno/functions/<name> 下拉起
// 一个隔离的 user worker 执行该函数。
//
// 本路由刻意保持精简，不做 JWT 校验（各函数自行鉴权；admin-create-user 的
// config.toml 为 verify_jwt=false，函数内部自查 admin 身份）。
// =============================================================================

Deno.serve(async (req: Request) => {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const serviceName = parts[1]

  if (!serviceName || serviceName === 'main') {
    return new Response(
      JSON.stringify({ error: 'Requested function was not found' }),
      { status: 404, headers: { 'content-type': 'application/json' } },
    )
  }

  const servicePath = `/home/deno/functions/${serviceName}`

  try {
    const worker = await EdgeRuntime.userWorkers.create({
      servicePath,
      memoryLimitMb: 256,
      workerTimeoutMs: 400_000,
      noModuleCache: false,
      // 把容器环境变量（含 SUPABASE_URL / SUPABASE_ANON_KEY /
      // SUPABASE_SERVICE_ROLE_KEY 等）透传给 user worker。
      envVars: Object.entries(Deno.env.toObject()),
    })
    return await worker.fetch(req)
  } catch (e) {
    const msg = (e && typeof e === 'object' && 'message' in e) ? (e as { message: string }).message : String(e)
    return new Response(
      JSON.stringify({ error: msg }),
      { status: 500, headers: { 'content-type': 'application/json' } },
    )
  }
})
