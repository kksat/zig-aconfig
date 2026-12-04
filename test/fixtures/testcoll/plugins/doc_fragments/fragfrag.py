from __future__ import annotations


class ModuleDocFragment(object):
    DOCUMENTATION = r'''
    options:
      frag_opt:
        description: Option contributed by a collection doc fragment.
        type: string
        default: from-fragment
      frag_list:
        description: List option from the fragment.
        type: list
        default:
          - x
          - y
    '''
    VARFRAG = r'''
    options:
      varfrag_opt:
        description: Option picked via the name.VAR fragment indirection.
        type: integer
        default: 7
    '''
