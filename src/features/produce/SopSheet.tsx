import { useMemo, useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { ArrowLeft, ChevronRight, Search } from 'lucide-react'
import * as api from '@/lib/api'
import type { MessageKey } from '@/lib/i18n/en'
import { useI18n } from '@/lib/i18n'
import { categoryColor, categoryLabel, ingName, recipeAltName, recipeMatches, recipeName, stepText } from '@/lib/recipes'
import { Badge, Empty, Input, Skeleton } from '@/ui/primitives'
import { Sheet } from '@/ui/Sheet'

const RK_LIST = ['recipes', 'list']
const RK_CATS = ['recipes', 'cats']

/** Read-only recipe/SOP browser for floor staff — no edit, no cost, no price anywhere. */
export function SopSheet({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { t, lang } = useI18n()
  const [q, setQ] = useState('')
  const [cat, setCat] = useState<number | null>(null)
  const [sel, setSel] = useState<string | null>(null)

  const list = useQuery({ queryKey: RK_LIST, queryFn: api.listRecipes, enabled: open })
  const cats = useQuery({ queryKey: RK_CATS, queryFn: api.listRecipeCategories, enabled: open })
  const detail = useQuery({ queryKey: ['recipes', 'one', sel], enabled: !!sel, queryFn: () => api.getRecipe(sel!) })

  const rows = useMemo(() => (list.data ?? [])
    .filter(r => r.status === 'published')
    .filter(r => cat == null || r.category === cat)
    .filter(r => recipeMatches(r, q)), [list.data, cat, q])

  function close() { setSel(null); setQ(''); setCat(null); onClose() }

  const r = detail.data
  const title = sel && r ? recipeName(r, lang) : t('prod.sop')

  return (
    <Sheet open={open} onClose={close} title={title} size="lg">
      {sel ? (
        <div className="sop-detail">
          <button type="button" className="sop-back" onClick={() => setSel(null)}><ArrowLeft size={15} /> {t('rec.backToList')}</button>
          {detail.isPending || !r ? <Skeleton variant="cards" rows={3} /> : (
            <>
              {r.cover_image && <img className="sop-hero" src={r.cover_image} alt="" />}
              <div className="sop-head" style={{ ['--cat' as string]: categoryColor(cats.data ?? [], r.category) }}>
                <span className="cat-chip on static"><span className="cat-dot" /> {categoryLabel(cats.data ?? [], r.category, lang)}</span>
                <h2>{recipeName(r, lang)}</h2>
                {recipeAltName(r, lang) && <div className="muted">{recipeAltName(r, lang)}</div>}
              </div>
              <div className="spec-grid">
                <div className="spec"><span>{t('rec.packSpec')}</span><b>{r.pack_spec || '—'}</b></div>
                <div className="spec"><span>{t('rec.shelfLife')}</span><b>{r.shelf_life || '—'}</b></div>
                <div className="spec"><span>{t('rec.vacuum')}</span><b>{r.vacuum_level || '—'}</b></div>
              </div>
              {r.allergens?.length > 0 && (
                <div className="chips mt-1">{r.allergens.map(a => <Badge key={a} tone="bad">{t(`allergen.${a}` as MessageKey)}</Badge>)}</div>
              )}
              {r.ingredients.length > 0 && (
                <section className="recipe-section">
                  <h3>{t('rec.ingredients')} <span className="muted">({r.ingredients.length})</span></h3>
                  <div className="ing-list">
                    {r.ingredients.map((ing, i) => (
                      <div key={ing.id || i} className="ing readonly">
                        {ing.image ? <img src={ing.image} alt="" /> : <span className="ing-initial">{(ingName(ing, lang) || '·')[0]}</span>}
                        <span className="ing-name">{ingName(ing, lang)}</span>
                        <span className="ing-qty">{ing.qty}</span>
                      </div>
                    ))}
                  </div>
                </section>
              )}
              {r.steps.length > 0 && (
                <section className="recipe-section">
                  <h3>{t('rec.steps')}</h3>
                  <ol className="step-list">
                    {r.steps.map((s, i) => (
                      <li key={s.id || i}><span className="step-n">{i + 1}</span>
                        <div className="grow"><p>{stepText(s, lang)}</p>{s.image && <img src={s.image} alt="" />}</div>
                      </li>
                    ))}
                  </ol>
                </section>
              )}
            </>
          )}
        </div>
      ) : (
        <div className="sop-list">
          <div className="sop-search"><Search size={16} /><Input placeholder={t('rec.search')} value={q} onChange={e => setQ(e.target.value)} /></div>
          <div className="cat-row">
            <button type="button" className={`cat-chip${cat == null ? ' on' : ''}`} onClick={() => setCat(null)}>{t('rec.all')}</button>
            {(cats.data ?? []).map(c => (
              <button key={c.id} type="button" className={`cat-chip${cat === c.id ? ' on' : ''}`} style={{ ['--cat' as string]: c.color }}
                onClick={() => setCat(cat === c.id ? null : c.id)}><span className="cat-dot" /> {lang === 'hu' ? c.name_hu : c.name_en}</button>
            ))}
          </div>
          {list.isPending ? <Skeleton rows={6} /> : rows.length === 0 ? <Empty title={t('rec.none')} /> : (
            <div className="stack">
              {rows.map(rc => (
                <button key={rc.id} type="button" className="sop-row" onClick={() => setSel(rc.id)}>
                  <span className="cat-dot" style={{ ['--cat' as string]: categoryColor(cats.data ?? [], rc.category) }} />
                  <span className="grow">
                    <span className="sop-row-name">{recipeName(rc, lang)}</span>
                    {recipeAltName(rc, lang) && <span className="muted small"> {recipeAltName(rc, lang)}</span>}
                  </span>
                  <ChevronRight size={16} className="muted" />
                </button>
              ))}
            </div>
          )}
        </div>
      )}
    </Sheet>
  )
}
