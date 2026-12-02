<script setup lang="ts">
import { ref, onMounted, onUnmounted, computed, watch } from 'vue'
import { useRouter } from 'vue-router'
import { supabase, API_BASE_URL } from '../services/supabase'
import NestConfigModal from '../components/NestConfigModal.vue'
import KitManagementSlideout from '../components/KitManagementSlideout.vue'
import type { NestGroup, NestJob, NestSheet } from '../types'
import { isDocumentItem, isReferenceOnlyItem } from '../utils/buildTracker'
import { getShopNoteSummary } from '../services/shopNotesApi'

const router = useRouter()

interface ProjectPart {
  id: string
  item_id: string
  item_number: string
  name: string
  quantity: number
  is_assembly: boolean
  has_routing: boolean
  is_manual: boolean
  est_time_min: number
  fixed_time_min: number  // per_line_item operations (don't multiply by qty)
  routing_count: number
  is_kit_sourced?: boolean  // Part comes pre-made from vendor kit
}

interface ProjectAssembly {
  id: string
  item_id: string
  item_number: string
  name: string
  quantity: number
}

interface MrpProject {
  id: string
  project_code: string
  description: string
  customer: string
  due_date: string
  start_date: string
  status: string
  top_assembly_id: string
  created_at: string
  assemblies?: ProjectAssembly[]
  parts?: ProjectPart[]
  print_packet_path?: string
  print_packet_generated_at?: string
}

const projects = ref<MrpProject[]>([])
const selectedProject = ref<MrpProject | null>(null)
const loading = ref(true)
const loadingParts = ref(false)
const error = ref('')
const showNewProjectModal = ref(false)
const showDetailPanel = ref(false)
const addAssemblyInput = ref('')
const addingAssembly = ref(false)
const updatingBom = ref(false)
const refDocSearch = ref('')
const refDocResults = ref<Array<{ id: string; item_number: string; name: string | null; revision: string | null }>>([])
const searchingRefDocs = ref(false)
const attachingRefDoc = ref(false)
const addPartInput = ref('')
const addingPart = ref(false)
const generatingPacket = ref(false)
const packetSuccess = ref('')
const packetUrl = ref<string | null>(null)
const packetUrls = ref<string[] | null>(null)  // For split packets
const showPacketConfirm = ref(false)  // Confirmation for regenerating existing packet
const showPacketDropdown = ref(false)  // Dropdown for split packet downloads
const showMoreNav = ref(false)  // "More" nav dropdown
const downloadingDXFs = ref(false)
const completionData = ref<{item_id: string, station_id: string}[]>([])

// Nesting state
const showNestModal = ref(false)
const nestGroups = ref<NestGroup[]>([])
const loadingNestGroups = ref(false)
const nestJobs = ref<NestJob[]>([])
const nestResults = ref<Map<string, NestSheet[]>>(new Map())
const nestPollingInterval = ref<ReturnType<typeof setInterval> | null>(null)

const newProject = ref({
  project_code: '',
  description: '',
  customer: '',
  due_date: '',
  start_date: ''
})

const statusOptions = ['Setup', 'Released', 'On Hold', 'Complete']

// Cost estimate state
interface CostEstimate {
  labor_cost: number
  material_cost: number
  outsourced_cost: number
  purchased_cost: number
  kit_cost: number
  overhead_multiplier: number
  subtotal: number
  total: number
}
const projectCost = ref<CostEstimate | null>(null)
const loadingCost = ref(false)

// Kit management state
const showKitSlideout = ref(false)

// Computed properties for selected project
const projectParts = computed(() => selectedProject.value?.parts || [])

const assemblies = computed(() =>
  projectParts.value.filter(p => p.is_assembly)
)

const parts = computed(() =>
  projectParts.value.filter(p => !p.is_assembly && !isDocumentItem(p.item_number) && !isReferenceOnlyItem(p.item_number))
)

const unroutedParts = computed(() =>
  projectParts.value.filter(p => !p.has_routing && !p.is_assembly && !isDocumentItem(p.item_number) && !isReferenceOnlyItem(p.item_number))
)

// Controlled documents (third-letter 'd' item numbers) attached as reference prints
const referenceDocs = computed(() =>
  projectParts.value.filter(p => isDocumentItem(p.item_number))
)

const totalParts = computed(() => projectParts.value.length)

const totalHours = computed(() => {
  // Total = fixed time (once per line item) + variable time (per unit × quantity)
  const totalMinutes = projectParts.value.reduce((sum, p) =>
    sum + p.fixed_time_min + (p.quantity * p.est_time_min), 0)
  return Math.round(totalMinutes / 60 * 10) / 10
})

// Format part number for display - strips MMC/SPN prefixes
function formatPartNumber(pn: string): string {
  const lower = pn.toLowerCase()
  if (lower.startsWith('mmc') || lower.startsWith('spn')) {
    return pn.slice(3)
  }
  return pn
}

const remainingHours = computed(() => {
  // Build a map of completed stations per item
  const completedByItem = new Map<string, Set<string>>()
  for (const c of completionData.value) {
    if (!completedByItem.has(c.item_id)) {
      completedByItem.set(c.item_id, new Set())
    }
    completedByItem.get(c.item_id)!.add(c.station_id)
  }

  // Sum time for parts that are NOT complete
  let remainingMinutes = 0
  let completeParts = 0
  for (const part of projectParts.value) {
    const completedStations = completedByItem.get(part.item_id)?.size || 0
    // A part is complete if it has routing and all stations are done
    const isComplete = part.has_routing && completedStations >= (part.routing_count || 1)
    if (isComplete) {
      completeParts++
    } else {
      // Part is not complete - add its time to remaining
      // Fixed time (once) + variable time (per qty)
      remainingMinutes += part.fixed_time_min + (part.quantity * part.est_time_min)
    }
  }
  return Math.round(remainingMinutes / 60 * 10) / 10
})

async function loadProjects() {
  loading.value = true
  error.value = ''

  try {
    const { data, error: queryError } = await supabase
      .from('mrp_projects')
      .select('*')
      .order('due_date', { ascending: true })

    if (queryError) throw queryError

    // Single query for all part counts (avoids N+1 hang risk)
    const { data: countData, error: countError } = await supabase
      .from('mrp_project_parts')
      .select('project_id')

    if (countError) throw countError

    const counts = new Map<string, number>()
    ;(countData || []).forEach((row: any) => {
      counts.set(row.project_id, (counts.get(row.project_id) || 0) + 1)
    })

    projects.value = (data || []).map(p => ({
      ...p,
      part_count: counts.get(p.id) || 0
    }))
  } catch (e: any) {
    error.value = e.message || 'Failed to load projects'
  } finally {
    loading.value = false
  }
}

async function refreshDashboard() {
  const previousProjectId = selectedProject.value?.id
  await loadProjects()
  if (previousProjectId) {
    const target = projects.value.find(p => p.id === previousProjectId)
    if (target) {
      selectedProject.value = target
      showDetailPanel.value = true
      await loadProjectParts(target.id)
    }
  }
}

async function loadProjectParts(projectId: string) {
  loadingParts.value = true

  try {
    const { data, error: queryError } = await supabase
      .from('mrp_project_parts')
      .select(`
        id,
        item_id,
        quantity,
        is_manual,
        items(item_number, name, is_supplier_part)
      `)
      .eq('project_id', projectId)
      .order('created_at', { ascending: true })

    if (queryError) throw queryError

    // Collect all item_ids for batched queries
    const itemIds = (data || []).map((pp: any) => pp.item_id)

    // Batch query 1: Get ALL routing data for all items at once
    const { data: allRoutingData } = await supabase
      .from('routing')
      .select('item_id, est_time_min, time_basis')
      .in('item_id', itemIds)

    // Build routing lookup map: item_id -> { steps, variableTime (per_unit), fixedTime (per_line_item) }
    const routingByItem = new Map<string, { steps: number, variableTime: number, fixedTime: number }>()
    for (const r of allRoutingData || []) {
      const existing = routingByItem.get(r.item_id) || { steps: 0, variableTime: 0, fixedTime: 0 }
      existing.steps++
      const time = r.est_time_min || 0
      if (r.time_basis === 'per_line_item') {
        existing.fixedTime += time  // Fixed time regardless of quantity
      } else {
        existing.variableTime += time  // Multiply by quantity
      }
      routingByItem.set(r.item_id, existing)
    }

    // Batch query 2: Get ALL BOM parent relationships to identify assemblies
    const { data: allBomData } = await supabase
      .from('bom')
      .select('parent_item_id')
      .in('parent_item_id', itemIds)

    // Build set of item_ids that are assemblies (have BOM children)
    const assemblyIds = new Set<string>()
    for (const b of allBomData || []) {
      assemblyIds.add(b.parent_item_id)
    }

    // Batch query 3: Get kit sourcing - parts that come pre-made from vendor
    const { data: kitSourceData } = await supabase
      .from('project_item_source')
      .select('item_id')
      .eq('project_id', projectId)
      .eq('source_type', 'kit')

    // Build set of kit-sourced item_ids
    const kitSourcedIds = new Set<string>()
    for (const ks of kitSourceData || []) {
      kitSourcedIds.add(ks.item_id)
    }

    // Batch query 4: Load completion data for this project
    const { data: compData } = await supabase
      .from('part_completion')
      .select('item_id, station_id')
      .eq('project_id', projectId)

    completionData.value = compData || []

    // Process parts using batched data (no additional queries needed)
    // Kit-sourced parts get synthetic receiving routing (9 min fixed) instead of manufacturing routing
    const KIT_RECEIVING_TIME = 9  // 5 min receiving + 2 min inspection + 2 min staging
    const partsWithRouting = (data || []).map((pp: any) => {
      const isKitSourced = kitSourcedIds.has(pp.item_id)
      const routing = routingByItem.get(pp.item_id) || { steps: 0, variableTime: 0, fixedTime: 0 }

      // Kit-sourced parts: use synthetic receiving routing (fixed time only)
      // Regular parts: use database routing
      const fixedTime = isKitSourced ? KIT_RECEIVING_TIME : routing.fixedTime
      const variableTime = isKitSourced ? 0 : routing.variableTime

      return {
        id: pp.id,
        item_id: pp.item_id,
        item_number: pp.items?.item_number || '',
        name: pp.items?.name || '',
        quantity: pp.quantity,
        is_assembly: assemblyIds.has(pp.item_id),
        has_routing: isKitSourced || routing.steps > 0,
        is_manual: pp.is_manual || false,
        est_time_min: variableTime,  // Per-unit time (multiply by qty)
        fixed_time_min: fixedTime,   // Per-line-item time (fixed)
        routing_count: isKitSourced ? 3 : routing.steps,  // 3 synthetic steps for kit parts
        is_kit_sourced: isKitSourced
      }
    })

    if (selectedProject.value) {
      selectedProject.value.parts = partsWithRouting
    }
  } catch (e: any) {
    error.value = e.message || 'Failed to load project parts'
  } finally {
    loadingParts.value = false
  }
}

async function selectProject(project: MrpProject) {
  selectedProject.value = { ...project, parts: [] }
  showDetailPanel.value = true
  packetUrl.value = null  // Clear packet URL when switching projects
  packetUrls.value = null
  packetSuccess.value = ''
  projectCost.value = null
  completionData.value = []  // Clear completion data when switching projects

  // Load parts, assemblies, cost estimate, and check for existing print packet in parallel
  await Promise.all([
    loadProjectParts(project.id),
    loadProjectAssemblies(project.id),
    loadExistingPacket(project.id),
    loadCostEstimate(project.id)
  ])
}

async function loadCostEstimate(projectId: string) {
  loadingCost.value = true
  try {
    const response = await fetch(`${API_BASE_URL}/mrp/projects/${projectId}/cost-estimate`)
    if (response.ok) {
      projectCost.value = await response.json()
    }
  } catch (e) {
    console.debug('Failed to load cost estimate:', e)
  } finally {
    loadingCost.value = false
  }
}

async function loadExistingPacket(projectId: string) {
  try {
    const response = await fetch(`${API_BASE_URL}/mrp/projects/${projectId}/print-packet`)

    if (response.ok) {
      const data = await response.json()
      if (data.url) {
        packetUrl.value = data.url
        // Handle split packets
        if (data.urls && data.urls.length > 1) {
          packetUrls.value = data.urls
        }
      }
    }
    // 404 means no packet exists - that's fine, just don't set URL
  } catch (e) {
    // Ignore errors - packet just won't be available
    console.debug('No existing print packet:', e)
  }
}

function closeDetailPanel() {
  showDetailPanel.value = false
  selectedProject.value = null
}

async function createProject() {
  try {
    const { data, error: insertError } = await supabase
      .from('mrp_projects')
      .insert({
        project_code: newProject.value.project_code,
        description: newProject.value.description,
        customer: newProject.value.customer,
        due_date: newProject.value.due_date || null,
        start_date: newProject.value.start_date || null
      })
      .select()
      .single()

    if (insertError) throw insertError

    showNewProjectModal.value = false
    newProject.value = { project_code: '', description: '', customer: '', due_date: '', start_date: '' }
    await loadProjects()

    // Auto-select the new project
    if (data) {
      selectProject(data)
    }
  } catch (e: any) {
    error.value = e.message || 'Failed to create project'
  }
}

async function updateProjectStatus(status: string) {
  if (!selectedProject.value) return

  try {
    const { error: updateError } = await supabase
      .from('mrp_projects')
      .update({ status })
      .eq('id', selectedProject.value.id)

    if (updateError) throw updateError
    selectedProject.value.status = status

    // Update in list
    const idx = projects.value.findIndex(p => p.id === selectedProject.value?.id)
    if (idx !== -1 && projects.value[idx]) {
      projects.value[idx]!.status = status
    }
  } catch (e: any) {
    error.value = e.message || 'Failed to update status'
  }
}

async function loadProjectAssemblies(projectId: string) {
  const { data, error: queryError } = await supabase
    .from('mrp_project_assemblies')
    .select(`
      id,
      item_id,
      quantity,
      items(item_number, name)
    `)
    .eq('project_id', projectId)
    .order('created_at', { ascending: true })

  if (queryError) throw queryError

  const assemblies: ProjectAssembly[] = (data || []).map((a: any) => ({
    id: a.id,
    item_id: a.item_id,
    item_number: a.items?.item_number || '',
    name: a.items?.name || '',
    quantity: a.quantity
  }))

  if (selectedProject.value) {
    selectedProject.value.assemblies = assemblies
  }
}

async function addAssembly() {
  if (!selectedProject.value || !addAssemblyInput.value.trim()) return

  addingAssembly.value = true
  error.value = ''

  try {
    const itemNumber = addAssemblyInput.value.trim().toLowerCase()

    const { data: item, error: itemError } = await supabase
      .from('items')
      .select('id, item_number, name')
      .eq('item_number', itemNumber)
      .single()

    if (itemError || !item) {
      throw new Error(`Item "${itemNumber}" not found`)
    }

    const { error: insertError } = await supabase
      .from('mrp_project_assemblies')
      .insert({
        project_id: selectedProject.value.id,
        item_id: item.id,
        quantity: 1
      })

    if (insertError) {
      if (insertError.code === '23505') {
        throw new Error(`Assembly "${itemNumber}" is already in this project`)
      }
      throw insertError
    }

    addAssemblyInput.value = ''
    await loadProjectAssemblies(selectedProject.value.id)
  } catch (e: any) {
    error.value = e.message || 'Failed to add assembly'
  } finally {
    addingAssembly.value = false
  }
}

async function removeAssembly(assemblyId: string) {
  if (!selectedProject.value) return

  try {
    const { error: deleteError } = await supabase
      .from('mrp_project_assemblies')
      .delete()
      .eq('id', assemblyId)

    if (deleteError) throw deleteError

    await loadProjectAssemblies(selectedProject.value.id)
  } catch (e: any) {
    error.value = e.message || 'Failed to remove assembly'
  }
}

async function updateAssemblyQty(assemblyId: string, newQty: number) {
  if (!selectedProject.value || newQty < 1) return

  try {
    const { error: updateError } = await supabase
      .from('mrp_project_assemblies')
      .update({ quantity: newQty })
      .eq('id', assemblyId)

    if (updateError) throw updateError

    const asm = selectedProject.value.assemblies?.find(a => a.id === assemblyId)
    if (asm) asm.quantity = newQty
  } catch (e: any) {
    error.value = e.message || 'Failed to update assembly quantity'
  }
}

// --- Reference documents (design books, build references) ---
let refDocSearchTimer: ReturnType<typeof setTimeout> | null = null
function onRefDocSearchInput() {
  if (refDocSearchTimer) clearTimeout(refDocSearchTimer)
  refDocSearchTimer = setTimeout(searchRefDocs, 250)
}

async function searchRefDocs() {
  const q = refDocSearch.value.trim()
  if (q.length < 1) {
    refDocResults.value = []
    return
  }
  searchingRefDocs.value = true
  try {
    // Document items: third letter 'd' (e.g. csd00010). Match on number or name.
    const { data, error: searchError } = await supabase
      .from('items')
      .select('id, item_number, name, revision')
      .ilike('item_number', '__d%')
      .or(`item_number.ilike.%${q}%,name.ilike.%${q}%`)
      .order('item_number')
      .limit(20)
    if (searchError) throw searchError
    refDocResults.value = (data || []).filter(i => isDocumentItem(i.item_number))
  } catch (e: any) {
    error.value = e.message || 'Reference document search failed'
  } finally {
    searchingRefDocs.value = false
  }
}

async function attachRefDoc(item: { id: string; item_number: string }) {
  if (!selectedProject.value || attachingRefDoc.value) return
  attachingRefDoc.value = true
  error.value = ''
  try {
    if (projectParts.value.some(p => p.item_id === item.id)) {
      throw new Error(`"${item.item_number}" is already attached`)
    }
    // is_manual = true so it survives BOM rebuilds (same as manually added parts)
    const { error: insertError } = await supabase
      .from('mrp_project_parts')
      .insert({
        project_id: selectedProject.value.id,
        item_id: item.id,
        quantity: 1,
        is_manual: true,
      })
    if (insertError) {
      if ((insertError as any).code === '23505') {
        throw new Error(`"${item.item_number}" is already attached`)
      }
      throw insertError
    }
    refDocSearch.value = ''
    refDocResults.value = []
    await loadProjectParts(selectedProject.value.id)
  } catch (e: any) {
    error.value = e.message || 'Failed to attach reference document'
  } finally {
    attachingRefDoc.value = false
  }
}

async function updateBom() {
  if (!selectedProject.value) return

  const assemblies = selectedProject.value.assemblies || []
  if (assemblies.length === 0) {
    error.value = 'Add at least one assembly before updating BOM'
    return
  }

  updatingBom.value = true
  error.value = ''

  try {
    const projectId = selectedProject.value.id

    // 1. Delete all BOM-derived parts
    const { error: deleteError } = await supabase
      .from('mrp_project_parts')
      .delete()
      .eq('project_id', projectId)
      .eq('is_manual', false)

    if (deleteError) throw deleteError

    // 2. Load ALL BOM relationships in a single query (avoids N+1 problem)
    const { data: allBomData } = await supabase
      .from('bom')
      .select('parent_item_id, child_item_id, quantity')

    // Build in-memory BOM lookup: parent_item_id -> children[]
    const bomMap = new Map<string, Array<{ child_item_id: string, quantity: number }>>()
    for (const b of allBomData || []) {
      if (!bomMap.has(b.parent_item_id)) {
        bomMap.set(b.parent_item_id, [])
      }
      bomMap.get(b.parent_item_id)!.push({
        child_item_id: b.child_item_id,
        quantity: b.quantity
      })
    }

    // 3. Add top-level assemblies as parts (they are produced items too)
    const allParts = new Map<string, { item_id: string, quantity: number }>()

    for (const asm of assemblies) {
      allParts.set(asm.item_id, { item_id: asm.item_id, quantity: asm.quantity })
    }

    // 4. Recursively explode all assemblies in memory (no database calls)
    const topAssemblyIds = new Set(assemblies.map(a => a.item_id))

    function explodeBomLocal(
      parentId: string,
      parentQty: number,
      visited: Set<string> = new Set()
    ) {
      // Circular reference protection
      if (visited.has(parentId)) return
      visited.add(parentId)

      const children = bomMap.get(parentId) || []
      for (const child of children) {
        const totalQty = child.quantity * parentQty

        // Skip top-level assemblies (they're tracked separately)
        if (topAssemblyIds.has(child.child_item_id)) continue

        const existing = allParts.get(child.child_item_id)
        if (existing) {
          existing.quantity += totalQty
        } else {
          allParts.set(child.child_item_id, { item_id: child.child_item_id, quantity: totalQty })
        }

        // Recurse into children (in memory, no await)
        explodeBomLocal(child.child_item_id, totalQty, new Set(visited))
      }
    }

    for (const asm of assemblies) {
      explodeBomLocal(asm.item_id, asm.quantity)
    }

    // 5. Get manual parts to avoid conflicts
    const { data: manualParts } = await supabase
      .from('mrp_project_parts')
      .select('item_id')
      .eq('project_id', projectId)
      .eq('is_manual', true)

    const manualItemIds = new Set((manualParts || []).map(p => p.item_id))

    // 6. Insert BOM-derived parts (skip items that exist as manual)
    const newParts = Array.from(allParts.entries())
      .filter(([itemId]) => !manualItemIds.has(itemId))
      .map(([_, part]) => ({
        project_id: projectId,
        item_id: part.item_id,
        quantity: part.quantity,
        is_manual: false
      }))

    if (newParts.length > 0) {
      const { error: insertError } = await supabase
        .from('mrp_project_parts')
        .insert(newParts)

      if (insertError) throw insertError
    }

    // 7. Update top_assembly_id for backward compat
    if (assemblies[0]) {
      await supabase
        .from('mrp_projects')
        .update({ top_assembly_id: assemblies[0].item_id })
        .eq('id', projectId)
    }

    await loadProjectParts(projectId)
    await loadProjects()
  } catch (e: any) {
    error.value = e.message || 'Failed to update BOM'
  } finally {
    updatingBom.value = false
  }
}

async function addManualPart() {
  if (!selectedProject.value || !addPartInput.value.trim()) return

  addingPart.value = true
  error.value = ''

  try {
    const itemNumber = addPartInput.value.trim().toLowerCase()

    const { data: item, error: itemError } = await supabase
      .from('items')
      .select('id, item_number')
      .eq('item_number', itemNumber)
      .single()

    if (itemError || !item) {
      throw new Error(`Item "${itemNumber}" not found`)
    }

    const existing = projectParts.value.find(p => p.item_id === item.id)
    if (existing) {
      throw new Error(`"${itemNumber}" is already in this project`)
    }

    const { error: insertError } = await supabase
      .from('mrp_project_parts')
      .insert({
        project_id: selectedProject.value.id,
        item_id: item.id,
        quantity: 1,
        is_manual: true
      })

    if (insertError) throw insertError

    addPartInput.value = ''
    await loadProjectParts(selectedProject.value.id)
    await loadProjects()
  } catch (e: any) {
    error.value = e.message || 'Failed to add part'
  } finally {
    addingPart.value = false
  }
}

async function removeProjectPart(partId: string) {
  if (!selectedProject.value) return

  try {
    const { error: deleteError } = await supabase
      .from('mrp_project_parts')
      .delete()
      .eq('id', partId)

    if (deleteError) throw deleteError

    await loadProjectParts(selectedProject.value.id)
    await loadProjects()
  } catch (e: any) {
    error.value = e.message || 'Failed to remove part'
  }
}

async function updatePartQty(partId: string, newQty: number) {
  if (!selectedProject.value || newQty < 1) return

  try {
    const { error: updateError } = await supabase
      .from('mrp_project_parts')
      .update({ quantity: newQty })
      .eq('id', partId)

    if (updateError) throw updateError

    const part = projectParts.value.find(p => p.id === partId)
    if (part) part.quantity = newQty
  } catch (e: any) {
    error.value = e.message || 'Failed to update quantity'
  }
}

async function deleteProject() {
  if (!selectedProject.value) return
  if (!confirm(`Delete project ${selectedProject.value.project_code}? This will also delete all associated parts.`)) return

  try {
    // Delete project assemblies first
    await supabase
      .from('mrp_project_assemblies')
      .delete()
      .eq('project_id', selectedProject.value.id)

    // Delete project parts
    await supabase
      .from('mrp_project_parts')
      .delete()
      .eq('project_id', selectedProject.value.id)

    // Delete project
    const { error: deleteError } = await supabase
      .from('mrp_projects')
      .delete()
      .eq('id', selectedProject.value.id)

    if (deleteError) throw deleteError

    closeDetailPanel()
    await loadProjects()
  } catch (e: any) {
    error.value = e.message || 'Failed to delete project'
  }
}

function requestGeneratePrintPacket() {
  if (!selectedProject.value) return

  // Check if a packet already exists
  if (packetUrl.value || packetUrls.value) {
    showPacketConfirm.value = true
    return
  }

  // No existing packet, generate directly
  generatePrintPacket()
}

async function generatePrintPacket() {
  if (!selectedProject.value) return

  showPacketConfirm.value = false  // Close confirmation if open
  generatingPacket.value = true
  error.value = ''
  packetSuccess.value = ''
  packetUrl.value = null
  packetUrls.value = null

  try {
    const response = await fetch(`${API_BASE_URL}/mrp/projects/${selectedProject.value.id}/print-packet`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json'
      }
    })

    if (!response.ok) {
      const data = await response.json()
      throw new Error(data.detail || 'Failed to generate print packet')
    }

    const data = await response.json()

    if (data.url) {
      packetUrl.value = data.url
      // Handle split packets
      if (data.urls && data.urls.length > 1) {
        packetUrls.value = data.urls
        packetSuccess.value = `Print packet generated (${data.parts} parts due to size)!`
      } else {
        packetSuccess.value = 'Print packet generated!'
      }
    }
  } catch (e: any) {
    error.value = e.message || 'Failed to generate print packet'
  } finally {
    generatingPacket.value = false
  }
}

function downloadPacket(index?: number) {
  if (packetUrls.value && packetUrls.value.length > 1) {
    // Multiple parts - download specific part or all
    if (index !== undefined && packetUrls.value[index]) {
      window.open(packetUrls.value[index], '_blank')
    } else {
      // Download all parts
      packetUrls.value.forEach((url, i) => {
        setTimeout(() => window.open(url, '_blank'), i * 500)
      })
    }
  } else if (packetUrl.value) {
    window.open(packetUrl.value, '_blank')
  }
}

async function downloadProjectDXFs() {
  if (!selectedProject.value) return

  downloadingDXFs.value = true
  error.value = ''

  try {
    // Call backend endpoint to get ZIP of all DXFs
    const response = await fetch(`${API_BASE_URL}/mrp/projects/${selectedProject.value.id}/download-dxfs`)

    if (!response.ok) {
      const data = await response.json()
      throw new Error(data.detail || 'Failed to download DXF files')
    }

    // Extract filename from Content-Disposition header (single source of truth from backend)
    const contentDisposition = response.headers.get('Content-Disposition')
    const filenameMatch = contentDisposition?.match(/filename="(.+)"/)
    const filename = filenameMatch?.[1] || `${selectedProject.value.project_code}_dxfs.zip`

    // Get the blob and trigger download
    const blob = await response.blob()
    const url = window.URL.createObjectURL(blob)
    const link = document.createElement('a')
    link.href = url
    link.download = filename
    document.body.appendChild(link)
    link.click()
    document.body.removeChild(link)
    window.URL.revokeObjectURL(url)
  } catch (e: any) {
    error.value = e.message || 'Failed to download DXF files'
  } finally {
    downloadingDXFs.value = false
  }
}

function goToRouting(itemNumber?: string) {
  if (itemNumber) {
    router.push({ path: '/mrp/routing', query: { item: itemNumber } })
  } else {
    router.push('/mrp/routing')
  }
}

function getStatusClass(status: string) {
  const classes: Record<string, string> = {
    'Setup': 'status-setup',
    'Released': 'status-released',
    'On Hold': 'status-hold',
    'Complete': 'status-complete'
  }
  return classes[status] || ''
}

function formatDate(date: string) {
  if (!date) return '-'
  return new Date(date).toLocaleDateString('en-US', {
    year: 'numeric',
    month: 'short',
    day: 'numeric'
  })
}

function goToShop() {
  router.push('/mrp/shop')
}

function goToRawMaterials() {
  router.push('/mrp/materials')
}

function goToProjectTracking() {
  router.push('/mrp/tracking')
}

function goToCostSettings() {
  router.push('/mrp/settings')
}

function goToKits() {
  router.push('/mrp/kits')
}

function goToCostReport() {
  const projectQuery = selectedProject.value ? `?project=${selectedProject.value.id}` : ''
  router.push(`/mrp/cost-report${projectQuery}`)
}

function goToAssistant() {
  router.push('/mrp/assistant')
}

function goToDesignBook() {
  router.push('/mrp/design-books')
}

function goToShopNotes() {
  router.push('/mrp/shop-notes')
}

// === Nesting Functions ===
// Note: openNestModal is used in template via @click

async function openNestModal() {
  if (!selectedProject.value) return
  showNestModal.value = true
  loadingNestGroups.value = true
  nestGroups.value = []

  try {
    const response = await fetch(`${API_BASE_URL}/nesting/projects/${selectedProject.value.id}/groups`)
    if (!response.ok) throw new Error('Failed to load nest groups')
    const data = await response.json()
    nestGroups.value = data.groups
  } catch (e: any) {
    error.value = e.message || 'Failed to load nest groups'
  } finally {
    loadingNestGroups.value = false
  }
}

async function submitNestJob(config: {
  material: string
  thickness: number
  sheetWidth: number
  sheetHeight: number
  sheetLabel: string
  spacing: number
  margin: number
  rotationStep: number
}) {
  if (!selectedProject.value) return
  showNestModal.value = false

  try {
    const response = await fetch(`${API_BASE_URL}/nesting/projects/${selectedProject.value.id}/nest`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        material: config.material,
        thickness: config.thickness,
        sheet_width_in: config.sheetWidth,
        sheet_height_in: config.sheetHeight,
        sheet_label: config.sheetLabel,
        spacing_in: config.spacing,
        margin_in: config.margin,
        rotation_step_deg: config.rotationStep,
      }),
    })

    if (!response.ok) {
      const data = await response.json()
      throw new Error(data.detail || 'Failed to create nest job')
    }

    // Refresh nest jobs list and start polling
    await loadNestJobs()
    startNestPolling()
  } catch (e: any) {
    error.value = e.message || 'Failed to start nesting'
  }
}

async function loadNestJobs() {
  if (!selectedProject.value) return

  try {
    const response = await fetch(`${API_BASE_URL}/nesting/projects/${selectedProject.value.id}/jobs`)
    if (!response.ok) return
    const data = await response.json()
    nestJobs.value = data.jobs || []

    // Load results for completed jobs
    for (const job of nestJobs.value) {
      if (job.status === 'completed' && !nestResults.value.has(job.id)) {
        await loadNestJobResults(job.id)
      }
    }
  } catch (e) {
    console.debug('Failed to load nest jobs:', e)
  }
}

async function loadNestJobResults(jobId: string) {
  try {
    const response = await fetch(`${API_BASE_URL}/nesting/jobs/${jobId}`)
    if (!response.ok) return
    const data = await response.json()
    if (data.results && data.results.length > 0) {
      nestResults.value.set(jobId, data.results)
    }
  } catch (e) {
    console.debug('Failed to load nest results:', e)
  }
}

function startNestPolling() {
  stopNestPolling()
  nestPollingInterval.value = setInterval(async () => {
    const hasActive = nestJobs.value.some(j => j.status === 'pending' || j.status === 'processing')
    if (!hasActive) {
      stopNestPolling()
      return
    }
    await loadNestJobs()
  }, 3000)
}

function stopNestPolling() {
  if (nestPollingInterval.value) {
    clearInterval(nestPollingInterval.value)
    nestPollingInterval.value = null
  }
}

async function downloadNestSheet(jobId: string, sheetIndex: number) {
  try {
    const response = await fetch(`${API_BASE_URL}/nesting/jobs/${jobId}/sheets/${sheetIndex}/download`)
    if (!response.ok) throw new Error('Failed to get download URL')
    const data = await response.json()
    if (data.url) {
      window.open(data.url, '_blank')
    }
  } catch (e: any) {
    error.value = e.message || 'Failed to download sheet'
  }
}

async function previewNestSheet(jobId: string, sheetIndex: number) {
  try {
    const response = await fetch(`${API_BASE_URL}/nesting/jobs/${jobId}/sheets/${sheetIndex}/svg`)
    if (!response.ok) throw new Error('SVG preview not available')
    const data = await response.json()
    if (data.url) {
      window.open(data.url, '_blank')
    }
  } catch (e: any) {
    error.value = e.message || 'Failed to load SVG preview'
  }
}

async function deleteNestJob(jobId: string) {
  if (!confirm('Delete this nest job and its output files?')) return
  try {
    const response = await fetch(`${API_BASE_URL}/nesting/jobs/${jobId}`, { method: 'DELETE' })
    if (!response.ok) throw new Error('Failed to delete nest job')
    // Remove from local state
    nestJobs.value = nestJobs.value.filter(j => j.id !== jobId)
    nestResults.value.delete(jobId)
  } catch (e: any) {
    error.value = e.message || 'Failed to delete nest job'
  }
}

function formatUtilization(util: number | null | undefined): string {
  if (util == null) return '-'
  return `${(util * 100).toFixed(1)}%`
}

// Load nest jobs when project is selected
watch(selectedProject, async (newVal) => {
  nestJobs.value = []
  nestResults.value = new Map()
  stopNestPolling()
  if (newVal) {
    await loadNestJobs()
    const hasActive = nestJobs.value.some(j => j.status === 'pending' || j.status === 'processing')
    if (hasActive) startNestPolling()
  }
})

const newShopNotes = ref(0)

async function loadShopNoteCount() {
  try {
    const summary = await getShopNoteSummary()
    newShopNotes.value = summary.new || 0
  } catch {
    newShopNotes.value = 0 // badge is best-effort
  }
}

onMounted(() => {
  loadProjects()
  loadShopNoteCount()
})

onUnmounted(() => {
  stopNestPolling()
})

// Explicitly expose template-used functions for vue-tsc
defineExpose({ openNestModal })
</script>

<template>
  <div class="mrp-dashboard">
    <header class="page-header">
      <div class="header-left">
        <h1>MRP Dashboard</h1>
      </div>
      <div class="header-actions">
        <!-- Primary nav tiles -->
        <button class="nav-btn routing" @click="goToRouting()">
          <span class="nav-dot routing"></span>
          Routing Editor
        </button>
        <button class="nav-btn shop" @click="goToShop">
          <span class="nav-dot shop"></span>
          Shop Terminal
        </button>
        <button class="nav-btn tracking" @click="goToProjectTracking">
          <span class="nav-dot tracking"></span>
          Project Tracking
        </button>
        <button class="nav-btn cost-report" @click="goToCostReport">
          <span class="nav-dot cost-report"></span>
          Cost Report
        </button>

        <!-- More dropdown -->
        <div class="more-dropdown" @mouseleave="showMoreNav = false">
          <button class="nav-btn more-btn" @click="showMoreNav = !showMoreNav">
            <i class="pi pi-ellipsis-h"></i>
            More
            <span v-if="newShopNotes > 0" class="nav-badge">{{ newShopNotes }}</span>
          </button>
          <div v-if="showMoreNav" class="more-dropdown-menu">
            <button class="dropdown-nav-btn materials" @click="goToRawMaterials(); showMoreNav = false">
              <span class="nav-dot materials"></span>
              Raw Materials
            </button>
            <button class="dropdown-nav-btn settings" @click="goToCostSettings(); showMoreNav = false">
              <span class="nav-dot settings"></span>
              Cost Settings
            </button>
            <button class="dropdown-nav-btn kits" @click="goToKits(); showMoreNav = false">
              <span class="nav-dot kits"></span>
              Vendor Kits
            </button>
            <button class="dropdown-nav-btn design-book" @click="goToDesignBook(); showMoreNav = false">
              <span class="nav-dot design-book"></span>
              Design Book
            </button>
            <button class="dropdown-nav-btn assistant" @click="goToAssistant(); showMoreNav = false">
              <span class="nav-dot assistant"></span>
              Ask PDM
            </button>
            <button class="dropdown-nav-btn shop-notes" @click="goToShopNotes(); showMoreNav = false">
              <span class="nav-dot shop-notes"></span>
              Shop Notes<span v-if="newShopNotes > 0" class="nav-badge">{{ newShopNotes }}</span>
            </button>
          </div>
        </div>

        <!-- Stacked action buttons -->
        <div class="action-btn-stack">
          <button class="refresh-btn" @click="refreshDashboard" :disabled="loading">
            <i :class="loading ? 'pi pi-spin pi-spinner' : 'pi pi-refresh'"></i>
            Refresh
          </button>
          <button class="primary-btn" @click="showNewProjectModal = true">
            <i class="pi pi-plus"></i>
            New Project
          </button>
        </div>
      </div>
    </header>

    <div v-if="error" class="error-message">
      <i class="pi pi-exclamation-triangle"></i>
      {{ error }}
      <button class="dismiss-btn" @click="error = ''">&times;</button>
    </div>

    <div v-if="packetSuccess" class="success-message">
      <i class="pi pi-check-circle"></i>
      {{ packetSuccess }}
      <button class="dismiss-btn" @click="packetSuccess = ''">&times;</button>
    </div>

    <div class="main-content">
      <!-- Projects Table -->
      <div class="projects-table-container" :class="{ 'panel-open': showDetailPanel }">
        <div v-if="loading" class="loading">
          <i class="pi pi-spin pi-spinner"></i>
          Loading projects...
        </div>

        <table v-else-if="projects.length > 0" class="projects-table">
          <thead>
            <tr>
              <th>Project Code</th>
              <th>Description</th>
              <th>Customer</th>
              <th>Due Date</th>
              <th>Status</th>
              <th>Parts</th>
            </tr>
          </thead>
          <tbody>
            <tr
              v-for="project in projects"
              :key="project.id"
              :class="{ selected: selectedProject?.id === project.id }"
              @click="selectProject(project)"
            >
              <td class="project-code">{{ project.project_code }}</td>
              <td>{{ project.description || '-' }}</td>
              <td>{{ project.customer || '-' }}</td>
              <td>{{ formatDate(project.due_date) }}</td>
              <td>
                <span :class="['status-badge', getStatusClass(project.status)]">
                  {{ project.status }}
                </span>
              </td>
              <td>{{ (project as any).part_count || 0 }}</td>
            </tr>
          </tbody>
        </table>

        <div v-else class="empty-state">
          <i class="pi pi-inbox"></i>
          <p>No MRP projects yet</p>
          <button class="primary-btn" @click="showNewProjectModal = true">
            Create First Project
          </button>
        </div>
      </div>

      <!-- Project Detail Panel -->
      <div class="detail-panel" :class="{ open: showDetailPanel }">
        <template v-if="selectedProject">
          <div class="panel-header">
            <h2>{{ selectedProject.project_code }}</h2>
            <button class="close-btn" @click="closeDetailPanel">&times;</button>
          </div>

          <div class="panel-content">
            <!-- Project Info -->
            <div class="info-section">
              <div class="info-row">
                <span class="label">Description</span>
                <span class="value">{{ selectedProject.description || '-' }}</span>
              </div>
              <div class="info-row">
                <span class="label">Customer</span>
                <span class="value">{{ selectedProject.customer || '-' }}</span>
              </div>
              <div class="info-row">
                <span class="label">Assemblies</span>
                <span class="value">{{ (selectedProject.assemblies?.length || 0) }} top-level</span>
              </div>
            </div>

            <!-- Stats Row -->
            <div class="stats-row">
              <div class="stat-box">
                <div class="stat-value">{{ formatDate(selectedProject.due_date) }}</div>
                <div class="stat-label">Due Date</div>
              </div>
              <div class="stat-box">
                <div class="stat-value">{{ formatDate(selectedProject.start_date) }}</div>
                <div class="stat-label">Start Date</div>
              </div>
              <div class="stat-box">
                <div class="stat-value">{{ totalParts }}</div>
                <div class="stat-label">Total Parts</div>
              </div>
              <div class="stat-box">
                <div class="stat-value">{{ totalHours }}h</div>
                <div class="stat-label">Est. Hours</div>
              </div>
              <div class="stat-box remaining-stat">
                <div class="stat-value">{{ remainingHours }}h</div>
                <div class="stat-label">Remaining</div>
              </div>
              <div class="stat-box cost-stat" v-if="projectCost">
                <div class="stat-value">${{ Math.round(projectCost.total).toLocaleString() }}</div>
                <div class="stat-label">Est. Cost</div>
              </div>
              <div class="stat-box cost-stat" v-else-if="loadingCost">
                <div class="stat-value">...</div>
                <div class="stat-label">Est. Cost</div>
              </div>
            </div>

            <!-- Cost Breakdown -->
            <div v-if="projectCost && projectCost.total > 0" class="cost-breakdown">
              <div class="section-label">Cost Breakdown</div>
              <div class="cost-rows">
                <div v-if="projectCost.labor_cost > 0" class="cost-row">
                  <span class="cost-label">Labor</span>
                  <span class="cost-value">${{ projectCost.labor_cost.toFixed(2) }}</span>
                </div>
                <div v-if="projectCost.material_cost > 0" class="cost-row">
                  <span class="cost-label">Material</span>
                  <span class="cost-value">${{ projectCost.material_cost.toFixed(2) }}</span>
                </div>
                <div v-if="projectCost.outsourced_cost > 0" class="cost-row">
                  <span class="cost-label">Outsourced</span>
                  <span class="cost-value">${{ projectCost.outsourced_cost.toFixed(2) }}</span>
                </div>
                <div v-if="projectCost.purchased_cost > 0" class="cost-row">
                  <span class="cost-label">Purchased</span>
                  <span class="cost-value">${{ projectCost.purchased_cost.toFixed(2) }}</span>
                </div>
                <div v-if="projectCost.kit_cost > 0" class="cost-row kit-cost">
                  <span class="cost-label">Vendor Kits</span>
                  <span class="cost-value">${{ projectCost.kit_cost.toFixed(2) }}</span>
                </div>
                <div class="cost-row cost-total">
                  <span class="cost-label">Total</span>
                  <span class="cost-value">${{ projectCost.total.toFixed(2) }}</span>
                </div>
              </div>
              <button class="manage-kits-btn" @click="showKitSlideout = true">
                <i class="pi pi-box"></i>
                Manage Kits
              </button>
            </div>

            <!-- Status -->
            <div class="status-section">
              <span class="label">Status</span>
              <select
                :value="selectedProject.status"
                @change="updateProjectStatus(($event.target as HTMLSelectElement).value)"
                :class="['status-select', getStatusClass(selectedProject.status)]"
              >
                <option v-for="status in statusOptions" :key="status" :value="status">
                  {{ status }}
                </option>
              </select>
            </div>

            <!-- Assembly List -->
            <div class="assembly-section">
              <div class="section-label">Top Assemblies</div>

              <div v-if="selectedProject.assemblies && selectedProject.assemblies.length > 0" class="assembly-list">
                <div v-for="asm in selectedProject.assemblies" :key="asm.id" class="assembly-item">
                  <span class="assembly-number">{{ asm.item_number }}</span>
                  <span class="assembly-name">{{ asm.name }}</span>
                  <button class="icon-btn danger" @click="removeAssembly(asm.id)" title="Remove assembly">
                    <i class="pi pi-times"></i>
                  </button>
                  <span class="assembly-qty-label">Qty:</span>
                  <input
                    type="number"
                    :value="asm.quantity"
                    min="1"
                    class="qty-input"
                    @change="updateAssemblyQty(asm.id, parseInt(($event.target as HTMLInputElement).value) || 1)"
                  />
                </div>
              </div>

              <div v-else class="empty-assembly-hint">
                No assemblies added yet
              </div>

              <div class="add-assembly-row">
                <input
                  v-model="addAssemblyInput"
                  placeholder="e.g., csa00010"
                  @keyup.enter="addAssembly"
                />
                <button
                  class="secondary-btn"
                  @click="addAssembly"
                  :disabled="addingAssembly || !addAssemblyInput.trim()"
                >
                  <i v-if="addingAssembly" class="pi pi-spin pi-spinner"></i>
                  <span v-else>+ Add</span>
                </button>
                <button
                  class="update-bom-btn"
                  @click="updateBom"
                  :disabled="updatingBom || !selectedProject.assemblies?.length"
                >
                  <i v-if="updatingBom" class="pi pi-spin pi-spinner"></i>
                  <span v-else>Update</span>
                </button>
              </div>
            </div>

            <!-- Reference Documents -->
            <div class="assembly-section">
              <div class="section-label">Reference Documents</div>

              <div v-if="referenceDocs.length > 0" class="assembly-list">
                <div v-for="doc in referenceDocs" :key="doc.id" class="assembly-item">
                  <span class="assembly-number">{{ doc.item_number }}</span>
                  <span class="assembly-name">{{ doc.name || 'Document' }}</span>
                  <button class="icon-btn danger" @click="removeProjectPart(doc.id)" title="Detach document">
                    <i class="pi pi-times"></i>
                  </button>
                </div>
              </div>
              <div v-else class="empty-assembly-hint">
                No reference documents attached
              </div>

              <div class="add-assembly-row refdoc-search-row">
                <input
                  v-model="refDocSearch"
                  placeholder="Search documents (e.g. csd, or 'design book')"
                  @input="onRefDocSearchInput"
                  @keyup.enter="searchRefDocs"
                />
                <i v-if="searchingRefDocs" class="pi pi-spin pi-spinner refdoc-spin"></i>
              </div>

              <div v-if="refDocResults.length > 0" class="refdoc-results">
                <button
                  v-for="r in refDocResults"
                  :key="r.id"
                  class="refdoc-result"
                  :disabled="attachingRefDoc || projectParts.some(p => p.item_id === r.id)"
                  @click="attachRefDoc(r)"
                >
                  <span class="refdoc-num">{{ r.item_number }}</span>
                  <span class="refdoc-name">{{ r.name || 'Document' }}</span>
                  <span v-if="r.revision" class="refdoc-rev">Rev {{ r.revision }}</span>
                  <span v-if="projectParts.some(p => p.item_id === r.id)" class="refdoc-tag attached">Attached</span>
                  <span v-else class="refdoc-tag add">+ Attach</span>
                </button>
              </div>
              <div v-else-if="refDocSearch.trim() && !searchingRefDocs" class="empty-assembly-hint">
                No matching documents
              </div>
            </div>

            <!-- Unrouted Parts Warning -->
            <div v-if="unroutedParts.length > 0" class="section warning-section">
              <div class="section-header warning">
                <i class="pi pi-exclamation-triangle"></i>
                Unrouted Parts ({{ unroutedParts.length }})
              </div>
              <div class="parts-list">
                <div
                  v-for="part in unroutedParts"
                  :key="part.id"
                  class="part-item clickable"
                >
                  <span class="part-number" @click="goToRouting(part.item_number)">
                    {{ formatPartNumber(part.item_number) }} <i class="pi pi-arrow-right"></i>
                    <span v-if="part.is_manual" class="manual-badge" title="Manually added">M</span>
                  </span>
                  <div class="part-actions">
                    <span class="part-qty-label">Qty:</span>
                    <input
                      type="number"
                      :value="part.quantity"
                      min="1"
                      class="qty-input"
                      @change="updatePartQty(part.id, parseInt(($event.target as HTMLInputElement).value) || 1)"
                      @click.stop
                    />
                    <button class="icon-btn danger" @click.stop="removeProjectPart(part.id)" title="Remove part">
                      <i class="pi pi-times"></i>
                    </button>
                  </div>
                </div>
              </div>
            </div>

            <!-- Assemblies -->
            <div v-if="assemblies.length > 0" class="section">
              <div class="section-header">Assemblies ({{ assemblies.length }})</div>
              <div class="parts-list">
                <div v-for="asm in assemblies" :key="asm.id" class="part-item">
                  <span class="part-number">{{ asm.item_number }}</span>
                  <div class="part-actions">
                    <span class="part-qty-label">Qty:</span>
                    <input
                      type="number"
                      :value="asm.quantity"
                      min="1"
                      class="qty-input"
                      @change="updatePartQty(asm.id, parseInt(($event.target as HTMLInputElement).value) || 1)"
                    />
                    <button class="icon-btn danger" @click="removeProjectPart(asm.id)" title="Remove">
                      <i class="pi pi-times"></i>
                    </button>
                  </div>
                </div>
              </div>
            </div>

            <!-- Parts -->
            <div v-if="parts.length > 0" class="section">
              <div class="section-header">Parts ({{ parts.length }})</div>
              <div class="parts-list">
                <div
                  v-for="part in parts"
                  :key="part.id"
                  class="part-item"
                  :class="{ 'has-warning': !part.has_routing }"
                >
                  <span class="part-number">
                    {{ formatPartNumber(part.item_number) }}
                    <i v-if="!part.has_routing" class="pi pi-exclamation-triangle warning-icon"></i>
                    <span v-if="part.is_manual" class="manual-badge" title="Manually added">M</span>
                  </span>
                  <div class="part-actions">
                    <span class="part-qty-label">Qty:</span>
                    <input
                      type="number"
                      :value="part.quantity"
                      min="1"
                      class="qty-input"
                      @change="updatePartQty(part.id, parseInt(($event.target as HTMLInputElement).value) || 1)"
                    />
                    <button class="icon-btn danger" @click="removeProjectPart(part.id)" title="Remove part">
                      <i class="pi pi-times"></i>
                    </button>
                  </div>
                </div>
              </div>
            </div>

            <!-- Add Manual Part -->
            <div class="add-part-section">
              <div class="add-assembly-row">
                <input
                  v-model="addPartInput"
                  placeholder="Add part by item number..."
                  @keyup.enter="addManualPart"
                />
                <button
                  class="secondary-btn"
                  @click="addManualPart"
                  :disabled="addingPart || !addPartInput.trim()"
                >
                  <i v-if="addingPart" class="pi pi-spin pi-spinner"></i>
                  <span v-else>+ Add Part</span>
                </button>
              </div>
            </div>

            <!-- Loading Parts -->
            <div v-if="loadingParts" class="loading-parts">
              <i class="pi pi-spin pi-spinner"></i>
              Loading parts...
            </div>

            <!-- Nesting Results -->
            <div v-if="nestJobs.length > 0" class="panel-section">
              <div class="section-header">
                <h3>Nesting Jobs</h3>
              </div>
              <div class="nest-jobs-list">
                <div
                  v-for="job in nestJobs"
                  :key="job.id"
                  class="nest-job-card"
                  :class="'nest-status-' + job.status"
                >
                  <div class="nest-job-header">
                    <span class="nest-job-label">
                      {{ job.material }} {{ job.thickness }}" - {{ job.sheet_label || `${job.sheet_width_in}x${job.sheet_height_in}` }}
                    </span>
                    <span class="nest-job-status" :class="'status-' + job.status">
                      <i v-if="job.status === 'pending' || job.status === 'processing'" class="pi pi-spin pi-spinner"></i>
                      {{ job.status }}
                    </span>
                  </div>
                  <div v-if="job.status === 'completed'" class="nest-job-results">
                    <span class="nest-stat">{{ job.sheets_used }} sheet{{ job.sheets_used !== 1 ? 's' : '' }}</span>
                    <span class="nest-stat">{{ job.total_parts_placed }} parts placed</span>
                    <span class="nest-stat">{{ formatUtilization(job.avg_utilization) }} avg utilization</span>
                  </div>
                  <div v-if="job.status === 'failed'" class="nest-job-error">
                    {{ job.error_message || 'Nesting failed' }}
                  </div>
                  <!-- Skipped parts warning -->
                  <div v-if="job.skipped_parts && job.skipped_parts.length > 0" class="nest-skipped-warning">
                    <i class="pi pi-exclamation-triangle"></i>
                    {{ job.skipped_parts.length }} part{{ job.skipped_parts.length !== 1 ? 's' : '' }} could not be nested:
                    <ul class="skipped-parts-list">
                      <li v-for="(sp, idx) in job.skipped_parts" :key="idx">
                        {{ sp.part_id }}<span v-if="sp.instance > 1"> #{{ sp.instance }}</span> &mdash; {{ sp.reason }}
                      </li>
                    </ul>
                  </div>
                  <!-- Sheet results -->
                  <div v-if="job.status === 'completed' && nestResults.has(job.id)" class="nest-sheets">
                    <div
                      v-for="sheet in nestResults.get(job.id)"
                      :key="sheet.sheet_index"
                      class="nest-sheet-group"
                    >
                      <span class="nest-sheet-label">
                        Sheet {{ sheet.sheet_index }}
                        <span v-if="sheet.utilization" class="sheet-util">({{ formatUtilization(sheet.utilization) }})</span>
                      </span>
                      <button
                        v-if="sheet.svg_path"
                        class="nest-sheet-btn preview-btn"
                        @click="previewNestSheet(job.id, sheet.sheet_index)"
                      >
                        <i class="pi pi-eye"></i>
                        Preview
                      </button>
                      <button
                        class="nest-sheet-btn"
                        @click="downloadNestSheet(job.id, sheet.sheet_index)"
                      >
                        <i class="pi pi-download"></i>
                        DXF
                      </button>
                    </div>
                  </div>
                  <button class="delete-nest-btn" @click="deleteNestJob(job.id)">
                    <i class="pi pi-trash"></i>
                    Delete Nest
                  </button>
                </div>
              </div>
            </div>

            <!-- Delete Project (at bottom of scrollable area) -->
            <div class="delete-project-section">
              <button class="danger-btn" @click="deleteProject">
                <i class="pi pi-trash"></i>
                Delete Project
              </button>
            </div>
          </div>

          <!-- Panel Footer Actions -->
          <div class="panel-footer">
            <div class="footer-left">
              <button
                class="primary-btn"
                @click="requestGeneratePrintPacket"
                :disabled="generatingPacket"
              >
                <i :class="generatingPacket ? 'pi pi-spin pi-spinner' : 'pi pi-print'"></i>
                {{ generatingPacket ? 'Generating...' : 'Print Packet' }}
              </button>
              <!-- Single packet download -->
              <button
                v-if="packetUrl && (!packetUrls || packetUrls.length <= 1)"
                class="success-btn"
                @click="downloadPacket()"
              >
                <i class="pi pi-download"></i>
                Download PDF
              </button>
              <!-- Split packet downloads - dropdown -->
              <div v-if="packetUrls && packetUrls.length > 1" class="packet-dropdown-wrapper">
                <button
                  class="success-btn"
                  @click="showPacketDropdown = !showPacketDropdown"
                >
                  <i class="pi pi-download"></i>
                  Download ({{ packetUrls.length }} parts)
                  <i :class="showPacketDropdown ? 'pi pi-chevron-up' : 'pi pi-chevron-down'" style="margin-left: 4px;"></i>
                </button>
                <div v-if="showPacketDropdown" class="packet-dropdown">
                  <button
                    class="dropdown-item"
                    @click="downloadPacket(); showPacketDropdown = false"
                  >
                    <i class="pi pi-download"></i>
                    Download All Parts
                  </button>
                  <div class="dropdown-divider"></div>
                  <button
                    v-for="(_url, i) in packetUrls"
                    :key="i"
                    class="dropdown-item"
                    @click="downloadPacket(i); showPacketDropdown = false"
                  >
                    <i class="pi pi-file-pdf"></i>
                    Part {{ i + 1 }}
                  </button>
                </div>
              </div>
              <button
                class="primary-btn nest-btn"
                @click="openNestModal"
                :disabled="loadingParts"
              >
                <i class="pi pi-th-large"></i>
                Nest DXFs
              </button>
              <button
                class="primary-btn"
                @click="downloadProjectDXFs"
                :disabled="downloadingDXFs || loadingParts"
              >
                <i :class="downloadingDXFs ? 'pi pi-spin pi-spinner' : 'pi pi-download'"></i>
                {{ downloadingDXFs ? 'Downloading...' : 'Download All DXFs' }}
              </button>
            </div>
          </div>
        </template>
      </div>
    </div>

    <!-- New Project Modal -->
    <div v-if="showNewProjectModal" class="modal-overlay" @click.self="showNewProjectModal = false">
      <div class="modal">
        <div class="modal-header">
          <h2>New MRP Project</h2>
          <button class="close-btn" @click="showNewProjectModal = false">&times;</button>
        </div>
        <form @submit.prevent="createProject" class="modal-body">
          <div class="form-field">
            <label>Project Code *</label>
            <input v-model="newProject.project_code" required placeholder="e.g., PRJ-2024-001" />
          </div>
          <div class="form-field">
            <label>Description</label>
            <input v-model="newProject.description" placeholder="Project description" />
          </div>
          <div class="form-field">
            <label>Customer</label>
            <input v-model="newProject.customer" placeholder="Customer name" />
          </div>
          <div class="form-row">
            <div class="form-field">
              <label>Start Date</label>
              <input v-model="newProject.start_date" type="date" />
            </div>
            <div class="form-field">
              <label>Due Date</label>
              <input v-model="newProject.due_date" type="date" />
            </div>
          </div>
          <div class="modal-actions">
            <button type="button" class="secondary-btn" @click="showNewProjectModal = false">
              Cancel
            </button>
            <button type="submit" class="primary-btn">
              Create Project
            </button>
          </div>
        </form>
      </div>
    </div>

    <!-- Nest Config Modal -->
    <NestConfigModal
      v-if="showNestModal"
      :groups="nestGroups"
      :loading="loadingNestGroups"
      @close="showNestModal = false"
      @submit="submitNestJob"
    />

    <!-- Kit Management Slideout -->
    <KitManagementSlideout
      v-if="showKitSlideout && selectedProject"
      :project-id="selectedProject.id"
      :project-code="selectedProject.project_code"
      @close="showKitSlideout = false"
      @updated="loadCostEstimate(selectedProject.id)"
    />

    <!-- Regenerate Print Packet Confirmation -->
    <div v-if="showPacketConfirm" class="modal-overlay" @click.self="showPacketConfirm = false">
      <div class="modal confirm-modal">
        <div class="modal-header">
          <h2>Regenerate Print Packet?</h2>
          <button class="close-btn" @click="showPacketConfirm = false">&times;</button>
        </div>
        <div class="modal-body">
          <p>A print packet already exists for this project. Regenerating will replace the existing packet.</p>
          <p class="confirm-note">This action cannot be undone.</p>
        </div>
        <div class="modal-actions">
          <button type="button" class="secondary-btn" @click="showPacketConfirm = false">
            Cancel
          </button>
          <button type="button" class="warning-btn" @click="generatePrintPacket">
            <i class="pi pi-refresh"></i>
            Regenerate
          </button>
        </div>
      </div>
    </div>
  </div>
</template>

<style scoped>
/* ============================================
   MRP DASHBOARD - DARK THEME (matches old system)
   ============================================ */

* {
  box-sizing: border-box;
}

.mrp-dashboard {
  min-height: 100vh;
  background: #020617;
  color: #e5e7eb;
  font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
  display: flex;
  flex-direction: column;
}

/* Header */
.page-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 20px;
  background: #020617;
  border-bottom: 1px solid #1e293b;
}

.header-left {
  display: flex;
  align-items: center;
  gap: 16px;
}

.back-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  background: #374151;
  border: none;
  color: #e5e7eb;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
}

.back-btn:hover {
  background: #4b5563;
}

.page-header h1 {
  font-size: 24px;
  margin: 0;
  color: #e5e7eb;
}

.subtitle {
  margin: 4px 0 0 0;
  color: #9ca3af;
  font-size: 13px;
}

.header-actions {
  display: flex;
  gap: 12px;
}

/* Buttons */
.nav-btn {
  display: flex;
  align-items: center;
  gap: 8px;
  background: #374151;
  border: none;
  color: white;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
}

.nav-btn:hover {
  background: #4b5563;
}

.nav-dot {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  flex-shrink: 0;
}

.nav-dot.routing { background: #3b82f6; }
.nav-dot.materials { background: #f97316; }
.nav-dot.shop { background: #eab308; }
.nav-dot.lookup { background: #22d3ee; }
.nav-dot.tracking { background: #a855f7; }
.nav-dot.settings { background: #10b981; }
.nav-dot.kits { background: #8b5cf6; }
.nav-dot.cost-report { background: #f472b6; }
.nav-dot.assistant { background: #38bdf8; }
.nav-dot.design-book { background: #14b8a6; }
.nav-dot.shop-notes { background: #f43f5e; }

.nav-badge {
  margin-left: 4px;
  background: #f43f5e;
  color: white;
  font-size: 11px;
  font-weight: 700;
  padding: 1px 6px;
  border-radius: 999px;
}

/* More dropdown */
.more-dropdown {
  position: relative;
}

.more-btn {
  min-width: 90px;
  justify-content: center;
}

.more-dropdown-menu {
  position: absolute;
  top: 100%;
  right: 0;
  margin-top: 8px;
  background: #1f2937;
  border: 1px solid #374151;
  border-radius: 8px;
  padding: 8px;
  display: flex;
  flex-direction: column;
  gap: 4px;
  z-index: 100;
  min-width: 180px;
  box-shadow: 0 10px 25px rgba(0, 0, 0, 0.3);
}

.dropdown-nav-btn {
  display: flex;
  align-items: center;
  gap: 8px;
  background: #374151;
  border: none;
  color: white;
  padding: 10px 14px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
  text-align: left;
  width: 100%;
}

.dropdown-nav-btn:hover {
  background: #4b5563;
}

/* Stacked action buttons */
.action-btn-stack {
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.action-btn-stack .refresh-btn,
.action-btn-stack .primary-btn {
  padding: 6px 12px;
  font-size: 12px;
}

.refresh-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  background: #059669;
  border: none;
  color: white;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 0.85rem;
  font-weight: 500;
}

.refresh-btn:hover:not(:disabled) {
  background: #047857;
}

.refresh-btn:disabled {
  opacity: 0.7;
  cursor: not-allowed;
}

.primary-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  background: #2563eb;
  border: none;
  color: white;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
}

.primary-btn:hover {
  background: #1d4ed8;
}

.primary-btn:disabled {
  background: #374151;
  color: #6b7280;
  cursor: not-allowed;
}

.secondary-btn {
  background: #374151;
  border: none;
  color: white;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
}

.secondary-btn:hover {
  background: #4b5563;
}

.danger-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  background: #dc2626;
  border: none;
  color: white;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
}

.danger-btn:hover {
  background: #b91c1c;
}

.success-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  background: #059669;
  border: none;
  color: white;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
}

.success-btn:hover {
  background: #047857;
}

.warning-btn {
  display: flex;
  align-items: center;
  gap: 6px;
  background: #d97706;
  border: none;
  color: white;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
}

.warning-btn:hover {
  background: #b45309;
}

/* Packet Download Dropdown */
.packet-dropdown-wrapper {
  position: relative;
}

.packet-dropdown {
  position: absolute;
  bottom: 100%;
  left: 0;
  margin-bottom: 4px;
  background: #1e293b;
  border: 1px solid #374151;
  border-radius: 6px;
  min-width: 180px;
  box-shadow: 0 -4px 12px rgba(0, 0, 0, 0.3);
  z-index: 200;
}

.packet-dropdown .dropdown-item {
  display: flex;
  align-items: center;
  gap: 8px;
  width: 100%;
  padding: 10px 14px;
  background: none;
  border: none;
  color: #d1d5db;
  font-size: 13px;
  cursor: pointer;
  text-align: left;
}

.packet-dropdown .dropdown-item:hover {
  background: #374151;
}

.packet-dropdown .dropdown-item:first-child {
  border-radius: 6px 6px 0 0;
}

.packet-dropdown .dropdown-item:last-child {
  border-radius: 0 0 6px 6px;
}

.packet-dropdown .dropdown-divider {
  height: 1px;
  background: #374151;
  margin: 4px 0;
}

/* Confirmation Modal */
.confirm-modal .modal-body p {
  margin: 0 0 8px 0;
  color: #d1d5db;
  font-size: 14px;
}

.confirm-modal .confirm-note {
  color: #f87171;
  font-size: 12px;
  font-style: italic;
}

.confirm-modal .modal-actions {
  padding: 16px 20px;
  display: flex;
  justify-content: flex-end;
  gap: 8px;
  border-top: 1px solid #374151;
}

/* Error/Status Messages */
.error-message {
  background: #7f1d1d;
  border-radius: 6px;
  padding: 8px 12px;
  margin: 12px 20px 0;
  display: flex;
  align-items: center;
  gap: 8px;
  color: #fca5a5;
  font-size: 12px;
}

.success-message {
  background: #065f46;
  border-radius: 6px;
  padding: 8px 12px;
  margin: 12px 20px 0;
  display: flex;
  align-items: center;
  gap: 8px;
  color: #6ee7b7;
  font-size: 12px;
}

.dismiss-btn {
  margin-left: auto;
  background: none;
  border: none;
  color: #fca5a5;
  font-size: 18px;
  cursor: pointer;
}

/* Main Content */
.main-content {
  flex: 1;
  display: flex;
  overflow: hidden;
  position: relative;
}

/* Projects Table Container */
.projects-table-container {
  flex: 1;
  padding: 20px;
  overflow: auto;
  transition: margin-right 0.3s ease;
}

.projects-table-container.panel-open {
  margin-right: 0;
}

.loading {
  text-align: center;
  padding: 48px;
  color: #9ca3af;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 12px;
}

/* Projects Table */
.projects-table {
  width: 100%;
  border-collapse: collapse;
  font-size: 13px;
}

.projects-table th {
  text-align: left;
  padding: 12px;
  background: #0f172a;
  font-size: 12px;
  font-weight: 600;
  color: #9ca3af;
  border-bottom: 1px solid #1e293b;
}

.projects-table td {
  padding: 12px;
  border-bottom: 1px solid #1e293b;
  color: #e5e7eb;
}

.projects-table tbody tr {
  cursor: pointer;
  transition: background 0.1s;
}

.projects-table tbody tr:hover {
  background: #0f172a;
}

.projects-table tbody tr.selected {
  background: #1e3a5f;
}

.project-code {
  font-weight: 600;
  color: #e5e7eb;
}

/* Status Badges */
.status-badge {
  display: inline-block;
  padding: 3px 8px;
  border-radius: 4px;
  font-size: 11px;
  font-weight: 500;
}

.status-setup { background: #7c3aed; color: white; }
.status-released { background: #059669; color: white; }
.status-hold { background: #d97706; color: white; }
.status-complete { background: #374151; color: #9ca3af; }

.unrouted-badge {
  background: #dc2626;
  color: white;
  padding: 2px 6px;
  border-radius: 3px;
  font-size: 10px;
  margin-left: 4px;
}

/* Empty State */
.empty-state {
  text-align: center;
  padding: 48px 24px;
  color: #6b7280;
  font-size: 13px;
}

.empty-state i {
  font-size: 48px;
  color: #374151;
  margin-bottom: 16px;
  display: block;
}

.empty-state p {
  color: #6b7280;
  margin-bottom: 20px;
}

/* Detail Panel */
.detail-panel {
  position: absolute;
  right: 0;
  top: 0;
  bottom: 0;
  width: 675px;
  background: #0f172a;
  border-left: 1px solid #1e293b;
  transform: translateX(100%);
  transition: transform 0.3s ease;
  display: flex;
  flex-direction: column;
  z-index: 100;
}

.detail-panel.open {
  transform: translateX(0);
}

.panel-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 16px;
  border-bottom: 1px solid #1e293b;
}

.panel-header h2 {
  margin: 0;
  font-size: 18px;
  color: #e5e7eb;
}

.close-btn {
  background: none;
  border: none;
  color: #9ca3af;
  font-size: 24px;
  cursor: pointer;
  line-height: 1;
}

.close-btn:hover {
  color: #e5e7eb;
}

.panel-content {
  flex: 1;
  overflow-y: auto;
  padding: 16px;
}

.panel-content::-webkit-scrollbar {
  width: 8px;
}

.panel-content::-webkit-scrollbar-track {
  background: #0f172a;
  border-radius: 4px;
}

.panel-content::-webkit-scrollbar-thumb {
  background: #374151;
  border-radius: 4px;
}

.panel-content::-webkit-scrollbar-thumb:hover {
  background: #4b5563;
}

/* Info Section */
.info-section {
  margin-bottom: 12px;
}

.info-row {
  margin-bottom: 12px;
}

.info-row .label {
  font-size: 11px;
  color: #9ca3af;
  margin-bottom: 2px;
}

.info-row .value {
  font-size: 14px;
  color: #e5e7eb;
}

/* Stats Grid */
.stats-row {
  display: grid;
  grid-template-columns: repeat(2, 1fr);
  gap: 12px;
  margin-bottom: 16px;
}

.stat-box {
  background: #020617;
  border-radius: 6px;
  padding: 12px;
  text-align: center;
}

.stat-value {
  font-size: 24px;
  font-weight: 600;
  color: #e5e7eb;
}

.stat-label {
  font-size: 11px;
  color: #9ca3af;
}

.cost-stat .stat-value {
  color: #10b981;
}

.remaining-stat .stat-value {
  color: #f59e0b;
}

/* Cost Breakdown */
.cost-breakdown {
  margin-bottom: 16px;
  background: #020617;
  border-radius: 6px;
  padding: 12px;
}

.cost-rows {
  margin-top: 6px;
}

.cost-row {
  display: flex;
  justify-content: space-between;
  padding: 3px 0;
  font-size: 13px;
}

.cost-label {
  color: #9ca3af;
}

.cost-value {
  color: #e5e7eb;
  font-family: monospace;
}

.cost-total {
  border-top: 1px solid #1e293b;
  margin-top: 4px;
  padding-top: 6px;
  font-weight: 600;
}

.cost-total .cost-value {
  color: #10b981;
}

.cost-row.kit-cost .cost-label {
  color: #a78bfa;
}

.cost-row.kit-cost .cost-value {
  color: #a78bfa;
}

.manage-kits-btn {
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  width: 100%;
  margin-top: 12px;
  padding: 8px 12px;
  border: 1px solid #334155;
  border-radius: 6px;
  background: #1e293b;
  color: #e5e7eb;
  font-size: 12px;
  cursor: pointer;
  transition: background 0.15s, border-color 0.15s;
}

.manage-kits-btn:hover {
  background: #334155;
  border-color: #475569;
}

/* Status Section */
.status-section {
  margin-bottom: 12px;
}

.status-section .label {
  font-size: 11px;
  color: #9ca3af;
  margin-bottom: 4px;
  display: block;
}

.status-select {
  width: 100%;
  padding: 8px;
  border-radius: 4px;
  border: 1px solid #1f2937;
  background: #020617;
  color: #e5e7eb;
  font-size: 13px;
  cursor: pointer;
}

.status-select:focus {
  outline: none;
  border-color: #38bdf8;
}

/* Assembly Section */
.assembly-section {
  margin-bottom: 16px;
}

.assembly-list {
  background: #020617;
  border-radius: 6px;
  padding: 8px;
  margin-bottom: 8px;
  max-height: 160px;
  overflow-y: auto;
  font-size: 12px;
}

.assembly-item {
  display: flex;
  align-items: center;
  gap: 8px;
  padding: 4px 0;
  border-bottom: 1px solid #1e293b;
}

.assembly-item:last-child {
  border-bottom: none;
}

.assembly-number {
  font-family: monospace;
  color: #e5e7eb;
  min-width: 80px;
}

.assembly-name {
  flex: 1;
  color: #9ca3af;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.assembly-qty-label {
  color: #6b7280;
  font-size: 11px;
}

.empty-assembly-hint {
  color: #6b7280;
  font-size: 12px;
  padding: 8px;
  text-align: center;
  background: #020617;
  border-radius: 6px;
  margin-bottom: 8px;
}

.section-label {
  font-size: 13px;
  font-weight: 600;
  margin-bottom: 8px;
  padding-bottom: 6px;
  border-bottom: 1px solid #1e293b;
  color: #e5e7eb;
}

.add-assembly-row {
  display: flex;
  gap: 8px;
}

.add-assembly-row input {
  flex: 1;
  padding: 8px;
  border-radius: 4px;
  border: 1px solid #1f2937;
  background: #020617;
  color: #e5e7eb;
  font-size: 13px;
}

.add-assembly-row input:focus {
  outline: none;
  border-color: #38bdf8;
}

/* Reference document search */
.refdoc-search-row {
  align-items: center;
  position: relative;
}

.refdoc-spin {
  color: #38bdf8;
  font-size: 14px;
}

.refdoc-results {
  display: flex;
  flex-direction: column;
  gap: 2px;
  margin-top: 6px;
  border: 1px solid #1f2937;
  border-radius: 4px;
  overflow: hidden;
}

.refdoc-result {
  display: flex;
  align-items: center;
  gap: 8px;
  padding: 7px 10px;
  background: #020617;
  border: none;
  border-bottom: 1px solid #111827;
  color: #e5e7eb;
  font-size: 12px;
  text-align: left;
  cursor: pointer;
}

.refdoc-result:last-child {
  border-bottom: none;
}

.refdoc-result:hover:not(:disabled) {
  background: #0f172a;
}

.refdoc-result:disabled {
  cursor: default;
  opacity: 0.6;
}

.refdoc-num {
  font-weight: 600;
  font-family: monospace;
}

.refdoc-name {
  flex: 1;
  color: #9ca3af;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.refdoc-rev {
  font-size: 11px;
  color: #6b7280;
}

.refdoc-tag {
  font-size: 11px;
  font-weight: 600;
  padding: 1px 7px;
  border-radius: 3px;
}

.refdoc-tag.add {
  color: #38bdf8;
  border: 1px solid #1e3a5f;
}

.refdoc-tag.attached {
  color: #6b7280;
}

/* Sections */
.section {
  margin-bottom: 16px;
}

.section-header {
  font-size: 13px;
  font-weight: 600;
  margin: 20px 0 10px;
  padding-bottom: 6px;
  border-bottom: 1px solid #1e293b;
  color: #e5e7eb;
}

.section-header.warning {
  color: #fca5a5;
  display: flex;
  align-items: center;
  gap: 6px;
}

.warning-section .section-header {
  margin-top: 0;
}

/* Parts List */
.parts-list {
  font-size: 12px;
  max-height: 200px;
  overflow-y: auto;
  background: #020617;
  border-radius: 6px;
  padding: 8px;
}

.parts-list::-webkit-scrollbar {
  width: 6px;
}

.parts-list::-webkit-scrollbar-track {
  background: #0f172a;
}

.parts-list::-webkit-scrollbar-thumb {
  background: #374151;
  border-radius: 3px;
}

.part-item {
  display: flex;
  justify-content: space-between;
  padding: 4px 0;
  border-bottom: 1px solid #1e293b;
}

.part-item:last-child {
  border-bottom: none;
}

.part-item.clickable {
  cursor: pointer;
}

.part-item.clickable:hover {
  color: #38bdf8;
}

.part-item.has-warning .part-number,
.part-item.no-routing {
  color: #fca5a5;
}

.part-number {
  font-family: monospace;
  color: #e5e7eb;
}

.warning-icon {
  color: #fca5a5;
  font-size: 10px;
  margin-left: 4px;
}

.part-qty {
  color: #9ca3af;
}

.part-qty-label {
  color: #6b7280;
  font-size: 11px;
  white-space: nowrap;
}

.part-actions {
  display: flex;
  align-items: center;
  gap: 4px;
  margin-left: auto;
}

.qty-input {
  width: 50px;
  padding: 3px 6px;
  border-radius: 4px;
  border: 1px solid #1f2937;
  background: #020617;
  color: #e5e7eb;
  font-size: 12px;
  text-align: center;
}

.qty-input:focus {
  outline: none;
  border-color: #38bdf8;
}

.qty-input::-webkit-inner-spin-button,
.qty-input::-webkit-outer-spin-button {
  -webkit-appearance: none;
  margin: 0;
}

.icon-btn {
  background: none;
  border: none;
  color: #6b7280;
  cursor: pointer;
  padding: 2px 4px;
  border-radius: 3px;
  font-size: 11px;
}

.icon-btn:hover {
  background: #1e293b;
}

.icon-btn.danger:hover {
  color: #f87171;
  background: #7f1d1d33;
}

.update-bom-btn {
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 4px;
  background: #059669;
  border: none;
  color: white;
  padding: 8px 16px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
  white-space: nowrap;
}

.update-bom-btn:hover:not(:disabled) {
  background: #047857;
}

.update-bom-btn:disabled {
  background: #374151;
  color: #6b7280;
  cursor: not-allowed;
}

.secondary-btn {
  display: flex;
  align-items: center;
  gap: 4px;
  background: #1d4ed8;
  border: none;
  color: white;
  padding: 8px 12px;
  border-radius: 6px;
  cursor: pointer;
  font-size: 13px;
  font-weight: 500;
  white-space: nowrap;
}

.secondary-btn:hover:not(:disabled) {
  background: #2563eb;
}

.secondary-btn:disabled {
  background: #374151;
  color: #6b7280;
  cursor: not-allowed;
}

.manual-badge {
  display: inline-block;
  background: #7c3aed;
  color: white;
  padding: 1px 4px;
  border-radius: 3px;
  font-size: 9px;
  font-weight: 600;
  margin-left: 4px;
  vertical-align: middle;
}

.add-part-section {
  margin-top: 12px;
  margin-bottom: 16px;
  padding-top: 8px;
  border-top: 1px solid #1e293b;
}

.loading-parts {
  text-align: center;
  padding: 16px;
  color: #9ca3af;
  font-size: 12px;
}

/* Panel Footer */
.panel-footer {
  padding: 12px;
  border-top: 1px solid #1e293b;
  display: flex;
  justify-content: flex-start;
  align-items: stretch;
  gap: 6px;
}

.footer-left {
  display: flex;
  gap: 6px;
  flex: 1;
}

.footer-left button {
  flex: 1;
  min-width: 0;
  white-space: normal;
  line-height: 1.2;
  padding: 8px 6px;
  text-align: center;
}

.delete-project-section {
  padding: 16px;
  margin-top: 24px;
}

.delete-project-section .danger-btn {
  width: 100%;
}

/* Modal */
.modal-overlay {
  position: fixed;
  inset: 0;
  background: rgba(0, 0, 0, 0.7);
  display: flex;
  align-items: center;
  justify-content: center;
  z-index: 1000;
}

.modal {
  background: #0f172a;
  border-radius: 8px;
  width: 100%;
  max-width: 400px;
}

.modal-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 16px 24px;
  border-bottom: 1px solid #1e293b;
}

.modal-header h2 {
  margin: 0;
  font-size: 16px;
  color: #e5e7eb;
}

.modal-body {
  padding: 24px;
}

.form-field {
  margin-bottom: 12px;
}

.form-field label {
  display: block;
  font-size: 11px;
  color: #9ca3af;
  margin-bottom: 4px;
}

.form-field input {
  width: 100%;
  padding: 8px;
  border-radius: 4px;
  border: 1px solid #1f2937;
  background: #020617;
  color: #e5e7eb;
  font-size: 13px;
  box-sizing: border-box;
}

.form-field input:focus {
  outline: none;
  border-color: #38bdf8;
}

.form-row {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 12px;
}

.modal-actions {
  display: flex;
  justify-content: flex-end;
  gap: 8px;
  margin-top: 20px;
}

/* === Nesting Styles === */

.nest-btn {
  background: #7c3aed;
}

.nest-btn:hover {
  background: #6d28d9;
}

.nest-jobs-list {
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.nest-job-card {
  background: #020617;
  border: 1px solid #1e293b;
  border-radius: 6px;
  padding: 10px 12px;
}

.nest-job-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-bottom: 4px;
}

.nest-job-label {
  font-size: 13px;
  font-weight: 500;
  color: #e5e7eb;
}

.nest-job-status {
  display: flex;
  align-items: center;
  gap: 4px;
  font-size: 11px;
  font-weight: 600;
  text-transform: uppercase;
  padding: 2px 8px;
  border-radius: 4px;
}

.nest-job-status.status-pending {
  color: #fbbf24;
  background: rgba(251, 191, 36, 0.1);
}

.nest-job-status.status-processing {
  color: #38bdf8;
  background: rgba(56, 189, 248, 0.1);
}

.nest-job-status.status-completed {
  color: #6ee7b7;
  background: rgba(110, 231, 183, 0.1);
}

.nest-job-status.status-failed {
  color: #fca5a5;
  background: rgba(252, 165, 165, 0.1);
}

.nest-job-results {
  display: flex;
  gap: 12px;
  font-size: 12px;
  color: #9ca3af;
  margin-bottom: 6px;
}

.nest-stat {
  display: flex;
  align-items: center;
  gap: 4px;
}

.nest-job-error {
  font-size: 12px;
  color: #fca5a5;
  margin-top: 4px;
}

.nest-skipped-warning {
  font-size: 12px;
  color: #fbbf24;
  background: rgba(251, 191, 36, 0.08);
  border: 1px solid rgba(251, 191, 36, 0.2);
  border-radius: 4px;
  padding: 6px 8px;
  margin-top: 6px;
}

.nest-skipped-warning i {
  margin-right: 4px;
}

.skipped-parts-list {
  margin: 4px 0 0 18px;
  padding: 0;
  list-style: disc;
}

.skipped-parts-list li {
  margin: 2px 0;
  color: #d4d4d8;
}

.nest-sheets {
  display: flex;
  flex-direction: column;
  gap: 6px;
  margin-top: 6px;
}

.nest-sheet-group {
  display: flex;
  align-items: center;
  gap: 6px;
}

.nest-sheet-label {
  color: #e5e7eb;
  font-size: 12px;
  min-width: 120px;
}

.nest-sheet-btn {
  display: flex;
  align-items: center;
  gap: 4px;
  background: #1e293b;
  border: 1px solid #334155;
  color: #e5e7eb;
  padding: 4px 10px;
  border-radius: 4px;
  cursor: pointer;
  font-size: 12px;
}

.nest-sheet-btn:hover {
  background: #334155;
  border-color: #475569;
}

.nest-sheet-btn.preview-btn {
  border-color: #0e7490;
  color: #22d3ee;
}

.nest-sheet-btn.preview-btn:hover {
  background: #164e63;
  border-color: #22d3ee;
}

.sheet-util {
  color: #9ca3af;
  font-size: 11px;
}

.delete-nest-btn {
  display: flex;
  align-items: center;
  gap: 4px;
  background: transparent;
  border: 1px solid #7f1d1d;
  color: #f87171;
  padding: 4px 10px;
  border-radius: 4px;
  cursor: pointer;
  font-size: 12px;
  margin-top: 6px;
  align-self: flex-start;
}

.delete-nest-btn:hover {
  background: #7f1d1d;
  color: #fecaca;
}
</style>
