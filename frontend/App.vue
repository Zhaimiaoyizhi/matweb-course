<script setup>
import { ref, computed, onMounted } from 'vue'

const names = {
  'Mechanical Properties': '力学性能', 'Physical Properties': '物理性能',
  'Thermal Properties': '热学性能', 'Electrical Properties': '电学性能',
}
const query = ref(''), keyword = ref(''), section = ref(''), filter = ref('')
const live = import.meta.env.MODE === 'live'
const thickness = ref(''), applied = ref(''), jump = ref(1)
const list = ref([]), total = ref(0), offset = ref(0), pageSize = 10
const card = ref(null), selected = ref(null), error = ref(''), busy = ref(false)
const dialog = ref(null), evidence = ref(null), row = ref(null), evidenceError = ref('')
const sections = computed(() => [...new Set(card.value?.items.map(r => r.section))])
const visible = computed(() => {
  const term = filter.value.trim().toLowerCase()
  return card.value.items.filter(r => (!section.value || r.section === section.value) &&
    [r.name, r.label, r.value, r.condition, r.comment].some(v => v?.toLowerCase().includes(term)))
})

async function get(url) {
  const res = await fetch('/api/' + url)
  if (!res.ok) throw new Error(String(res.status))
  return res.json()
}

async function search(start = 0, preferred = false) {
  if (busy.value) return
  busy.value = true
  error.value = ''
  if (!start) keyword.value = query.value.trim()
  card.value = selected.value = null
  try {
    const params = new URLSearchParams({ q: keyword.value, limit: pageSize, offset: start })
    const data = await get('materials?' + params)
    if (data.mode !== (live ? 'live' : 'sample')) throw new Error('Unexpected data source')
    list.value = data.items
    total.value = data.total
    offset.value = start
    jump.value = 1 + start / pageSize
    const first = (preferred && !live && data.items.find(m => m.grade)) || data.items[0]
    if (first) await select(first)
  } catch {
    list.value = []
    total.value = 0
    error.value = live ? '全量库连接失败，请检查 Mac 及 SSH 连接，恢复后重新搜索。' : '材料目录加载失败，请检查本地查询服务后重试。'
  } finally { busy.value = false }
}

async function select(material, start = 0, mm = '') {
  selected.value = material
  busy.value = true
  if (card.value?.id !== material.id) filter.value = ''
  section.value = error.value = ''
  thickness.value = applied.value = mm
  card.value = null
  try {
    const params = new URLSearchParams({ offset: start })
    if (mm !== '') params.set('thickness_mm', mm)
    const data = await get('materials/' + material.id + '?' + params)
    card.value = { ...data, offset: start }
  } catch {
    error.value = '未能读取材料数据，请重新选择材料。'
  } finally { busy.value = false }
}

async function inspect(item) {
  row.value = item
  evidence.value = null
  evidenceError.value = ''
  dialog.value.showModal()
  const params = new URLSearchParams({ version: item.version, catalog: item.catalog })
  try {
    const data = await get('observations/' + item.id + '?' + params)
    if (row.value === item) evidence.value = data
  } catch {
    if (row.value === item) evidenceError.value = '无法打开这条证据，请关闭后重试。'
  }
}

function clearSearch() {
  query.value = ''
  search(0, true)
}
function changePage(page) {
  query.value = keyword.value
  search((page - 1) * pageSize)
}
onMounted(clearSearch)
</script>

<template>
  <header>
    <div class="brand">
      <svg width="34" height="34" viewBox="0 0 34 34" aria-hidden="true">
        <path fill="#fff" d="M1 10 17 2l16 8-16 8z"/>
        <path fill="none" stroke="#84e6ee" stroke-width="3" d="m2 16 15 7.5L32 16M2 23l15 7.5L32 23"/>
      </svg>
      <strong>MatWeb</strong><span>工程材料数据库</span>
    </div>
    <span class="edition">{{ live ? '全量库 · 只读' : '本地样本库' }}</span>
  </header>
  <div class="workspace">
    <aside>
      <div class="line"><h2>材料目录</h2><small>共 {{ total.toLocaleString('zh-CN') }} 种</small></div>
      <form @submit.prevent="search()">
        <input v-model="query" type="search" aria-label="搜索材料" placeholder="名称、牌号或样本号" :disabled="busy">
        <button class="primary" :disabled="busy">搜索</button>
      </form>
      <button v-if="keyword" class="reset" :disabled="busy" @click="clearSearch">‹ 返回全部材料</button>
      <select v-if="list.length" aria-label="选择材料" :value="selected?.id" :disabled="busy"
        @change="select(list[$event.target.selectedIndex])">
        <option v-for="m in list" :key="m.id" :value="m.id">{{ m.sample_no }}　{{ m.full_name }}</option>
      </select>
      <nav aria-label="材料列表">
        <button v-for="m in list" :key="m.id" :aria-current="selected?.id === m.id"
          :disabled="busy" @click="select(m)">
          <small>{{ m.sample_no }}</small>{{ m.full_name }}
        </button>
      </nav>
      <form v-if="total > pageSize" class="pager" @submit.prevent="changePage(jump)">
        <button type="button" :disabled="busy || !offset" @click="changePage(offset/pageSize)">上一页</button>
        <input v-model.number="jump" type="number" aria-label="输入页码后回车" min="1" required :max="Math.ceil(total/pageSize)">
        / {{ Math.ceil(total / pageSize) }}
        <button type="button" :disabled="busy || offset+pageSize >= total" @click="changePage(offset/pageSize+2)">下一页</button>
      </form>
    </aside>

    <main :aria-busy="busy">
      <div class="state" v-if="error" role="alert">{{ error }}</div>
      <div class="state" v-else-if="busy">正在读取材料…</div>
      <div class="state" v-else-if="!card">未找到相关材料，请尝试其他名称、牌号或样本号。</div>
      <template v-else>
        <div class="title">
          <div>
            <div class="meta">样本号 <b>{{ card.sample_no }}</b>
              <template v-if="card.grade">　/　牌号 <b>{{ card.grade }}</b></template>
            </div>
            <h1>{{ card.full_name }}</h1>
          </div>
          <svg class="plate" viewBox="0 0 210 90" aria-hidden="true">
            <defs><pattern id="cut" width="5" height="5" patternUnits="userSpaceOnUse">
              <path d="M0 5 5 0" stroke="#6589cd" stroke-width=".9"/></pattern></defs>
            <g stroke="#456db3" stroke-linejoin="round">
              <path fill="#d9e7ff" d="m20 45 112-36 56 17L76 62Z"/>
              <path fill="url(#cut)" d="M20 45v14l56 17V62Z"/>
              <path fill="#a8c6f0" d="M76 62v14l112-36V26Z"/>
              <path d="M8 42 80 64m-6 20 119-38M88 52l64-21M37 45l88-28" stroke-dasharray="4 3"/>
              <path d="M190 26h17m-17 14h17m-6-24v35m-3-28 3 3 3-3m-6 20 3-3 3 3" fill="none"/>
            </g>
          </svg>
        </div>
        <form class="thickness" @submit.prevent="select(selected, 0, thickness)">
          <label for="mm">板厚匹配</label>
          <input id="mm" type="number" min="0.000001" step="any" v-model="thickness" placeholder="不限"> mm
          <button class="link">应用</button>
          <button v-if="applied !== ''" type="button" @click="select(selected)">清除</button>
          <small v-if="applied !== ''">仅显示厚度条件包含 {{ applied }} mm 的记录</small>
        </form>
        <div class="tools">
          <div class="tabs" aria-label="性能分类">
            <button v-for="s in ['', ...sections]" :key="s" :aria-pressed="section === s"
              @click="section = s">{{ s ? names[s] || s : '全部性能' }}</button>
          </div>
          <input type="search" v-model="filter" aria-label="筛选性能" placeholder="筛选性能、值或条件">
        </div>
        <div v-if="card.offset || card.next_offset" class="pager">
          <button :disabled="!card.offset" @click="select(selected,card.offset-100,applied)">上一页</button>
          仅筛选当前页（{{ card.offset+1 }}–{{ card.offset+card.items.length }}）
          <button :disabled="!card.next_offset" @click="select(selected,card.next_offset,applied)">下一页</button>
        </div>
        <div class="scroll">
          <table>
            <thead><tr><th>性能项目 <span>· {{ visible.length }}</span></th><th>采用值</th><th>条件与备注</th><th>来源证据</th></tr></thead>
            <tbody>
              <tr v-for="r in visible" :key="r.id">
                <td>{{ r.name }}<small v-if="r.label !== r.name">{{ r.label }}</small></td>
                <td><strong>{{ r.value }}</strong>
                  <span v-if="r.qualifier" class="tag">{{ r.qualifier === 'typical' ? '典型值' : r.qualifier }}</span>
                  <span v-if="r.pending" class="tag">待核对</span>
                </td>
                <td>{{ r.condition || r.comment || '—' }}<small v-if="r.condition">{{ r.comment }}</small></td>
                <td><button class="link" @click="inspect(r)" :aria-label="'查看第 ' + r.row_no + ' 行证据'">第 {{ r.row_no }} 行 ↗</button></td>
              </tr>
            </tbody>
          </table>
          <p v-if="!visible.length" class="state">没有匹配的性能记录，请调整筛选条件。</p>
        </div>
      </template>
    </main>
  </div>

  <dialog ref="dialog" aria-labelledby="detail-title" @close="row = null">
    <div class="line"><h2 id="detail-title">来源证据</h2>
      <button class="close" autofocus @click="dialog.close()" aria-label="关闭证据">×</button>
    </div>
    <template v-if="evidence && row">
      <p class="meta">{{ evidence.material.full_name }}　/　第 {{ evidence.block.row_no }} 行</p>
      <h3>{{ row.name }}　<strong>{{ row.value }}</strong></h3>
      <dl>
        <dt>性能名称</dt><dd>{{ evidence.source_display.label.trim() || evidence.property.source_name }}</dd>
        <dt>公制原值</dt><dd>{{ evidence.source_display.metric }}</dd>
        <dt>英制原值</dt><dd>{{ evidence.source_display.english || '—' }}</dd>
        <dt>采用条件</dt><dd>{{ evidence.adopted.condition_note || '—' }}</dd>
        <dt>原表备注</dt><dd>{{ evidence.source_display.comment || '—' }}</dd>
        <dt>记录编号</dt><dd>{{ evidence.id }}　版本 v{{ evidence.version }}　词典 v{{ evidence.catalog }}</dd>
      </dl>
      <p class="source">来源 · {{ evidence.source.source_site }}　样本 {{ evidence.source.sample_no }}</p>
    </template>
    <p v-else>{{ evidenceError || '读取原表记录…' }}</p>
  </dialog>
</template>
