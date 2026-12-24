import { describe, expect, it } from 'vitest'
import { modules, moduleByPath } from './moduleRegistry'

describe('ERP navigation workflow', () => {
  it('keeps commercial pages in customer-to-invoice order', () => {
    expect(modules.filter(item => item.section === 'COMMERCIAL').map(item => item.path)).toEqual([
      '/estimates-boq',
      '/sales-invoicing',
    ])
  })

  it('groups project cost setup, budgets and variance analysis together', () => {
    expect(modules.filter(item => item.section === 'OPERATIONS').map(item => item.path)).toEqual([
      '/project-costs',
      '/project-budgets',
      '/budget-vs-actual',
      '/procurement',
      '/site-operations',
    ])
  })

  it('keeps finance workflows together and preserves unique routes', () => {
    expect(modules.filter(item => item.section === 'FINANCE').map(item => item.path)).toEqual([
      '/accounting',
      '/expense-allocation',
      '/supplier-statements',
      '/reports',
    ])
    expect(new Set(modules.map(item => item.path)).size).toBe(modules.length)
    expect(moduleByPath['/supplier-statements']?.label).toBe('Supplier Statements & Ageing')
  })
})
