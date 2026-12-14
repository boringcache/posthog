const assert = require('node:assert/strict')
const http = require('node:http')
const monitor = require('../.github/scripts/monitor-github-rate-limit.js')

async function main() {
    const sampler = Number(process.argv[2])
    const remaining = [900, 100, 0][sampler - 1]
    assert.ok(Number.isInteger(remaining))
    const received = []
    const receiver = http.createServer(async (req, res) => {
        const chunks = []
        for await (const chunk of req) chunks.push(chunk)
        received.push({path: req.url, method: req.method, ...JSON.parse(Buffer.concat(chunks))})
        res.end('ok')
    })
    await new Promise(resolve => receiver.listen(0, '127.0.0.1', resolve))
    try {
        const outputs = {}
        const github = {async request(route, options) {
            assert.equal(route, 'GET /installation/repositories')
            assert.equal(options.per_page, 100)
            const response = {
                data: {repositories: [{full_name: 'boringcache/posthog'}]},
                headers: {'x-ratelimit-limit': '1000', 'x-ratelimit-reset': String(Math.floor(Date.now()/1000)+600),
                    'x-ratelimit-remaining': String(remaining), 'x-ratelimit-used': String(1000-remaining)}
            }
            if (remaining === 0) throw Object.assign(new Error('fixture bucket exhausted'), {response: {...response, status: 403, data: {}}})
            return response
        }}
        process.env.POSTHOG_DEVEX_PROJECT_API_TOKEN = 'local-fixture'
        await monitor({github, context: {eventName: 'schedule', repo: {owner: 'boringcache', repo: 'posthog'}},
            core: {info: console.log, warning: console.warn, setOutput: (k,v) => {outputs[k]=v}}},
            {source: 'depot_ambient', probe: 'headers', fetch: (url, options) =>
                fetch('http://127.0.0.1:'+receiver.address().port+new URL(url).pathname, options)})
        assert.deepEqual(outputs, {emitted: '1', failures: '0'})
        assert.equal(received.length, 1)
        const event = received[0]
        assert.equal(event.method, 'POST')
        assert.equal(event.path, '/capture/')
        assert.equal(event.event, 'github_rate_limit_observed')
        assert.equal(event.properties.source, 'depot_ambient')
        assert.equal(event.properties.remaining, remaining)
        assert.equal(event.properties.used, 1000-remaining)
        console.log(JSON.stringify({sampler, remaining, event: event.event, captured: 1}))
    } finally {receiver.close()}
}
main().catch(e => {console.error(e); process.exitCode = 1})
