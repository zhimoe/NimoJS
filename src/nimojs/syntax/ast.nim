## AST definitions for ECMAScript 2024+ (with TypeScript erasure).

import ./token

type
  NodeKind* = enum
    # Program
    nkProgram

    # Statements
    nkBlockStmt
    nkEmptyStmt
    nkExprStmt
    nkIfStmt
    nkWhileStmt
    nkDoWhileStmt
    nkForStmt
    nkForInStmt
    nkForOfStmt
    nkSwitchStmt
    nkSwitchCase
    nkBreakStmt
    nkContinueStmt
    nkReturnStmt
    nkThrowStmt
    nkTryStmt
    nkCatchClause
    nkWithStmt
    nkLabeledStmt
    nkDebuggerStmt

    # Declarations
    nkVarDecl
    nkVarDeclarator
    nkFuncDecl
    nkClassDecl

    # Module declarations
    nkImportDecl
    nkImportSpec
    nkExportNamedDecl
    nkExportDefaultDecl
    nkExportAllDecl
    nkExportSpec

    # Patterns (binding & destructuring)
    nkArrayPattern
    nkObjectPattern
    nkObjectPatternProp
    nkRestElement
    nkAssignPattern

    # Class members
    nkMethodDef
    nkFieldDef
    nkStaticBlock

    # Expressions
    nkIdent
    nkPrivateIdent
    nkThisExpr
    nkSuperExpr
    nkNullLit
    nkBoolLit
    nkNumberLit
    nkBigIntLit
    nkStringLit
    nkRegexLit
    nkTemplateLit
    nkTaggedTemplateExpr
    nkArrayExpr
    nkObjectExpr
    nkProperty
    nkSpreadElement
    nkFuncExpr
    nkArrowFuncExpr
    nkClassExpr
    nkUnaryExpr
    nkUpdateExpr
    nkBinaryExpr
    nkLogicalExpr
    nkAssignExpr
    nkConditionalExpr
    nkSequenceExpr
    nkMemberExpr
    nkCallExpr
    nkNewExpr
    nkChainExpr
    nkYieldExpr
    nkAwaitExpr
    nkMetaProperty    # new.target, import.meta
    nkImportExpr      # import(specifier)

  VarKind* = enum
    vkVar
    vkLet
    vkConst

  PropKind* = enum
    pkInit
    pkGet
    pkSet
    pkMethod

  ImportSpecKind* = enum
    iskNamed
    iskDefault
    iskNamespace

  Node* = ref object
    kind*: NodeKind
    pos*: SourcePos
    endPos*: SourcePos

    # Common fields
    name*: string              # Ident, PrivateIdent, label, func/class name, operator, specifier
    raw*: string               # Raw string / source slice
    flags*: string             # Regex flags
    numVal*: float64           # Number literal
    boolVal*: bool             # Bool literal / isAsync / isStatic / isComputed / isPrefix / isOptional / isDelegate / isStrict / isModule
    isGenerator*: bool
    isAsync*: bool
    isStatic*: bool
    isComputed*: bool
    isShorthand*: bool
    isOptional*: bool          # ?. member / call
    isPrefix*: bool            # ++x vs x++
    isDelegate*: bool          # yield*
    isForAwait*: bool          # for await (... of ...)
    isStrict*: bool            # "use strict"
    isModule*: bool            # Program is ES module
    varKind*: VarKind
    propKind*: PropKind
    importKind*: ImportSpecKind
    op*: TokenKind

    # Child nodes
    left*: Node                # Binary/Logical/Assign left, Member object, ForIn/Of left, VarDeclarator id, Property key, Catch param, Class superClass
    right*: Node               # Binary/Logical/Assign right, Member prop, ForIn/Of right, VarDeclarator init, Property value, AssignPattern default
    test*: Node                # If/While/DoWhile/For/Conditional/SwitchCase test, Switch discriminant
    consequent*: Node          # If then, Conditional consequent
    alternate*: Node           # If else, Conditional alternate
    body*: Node                # Function/Class/Loop/Labeled/Catch/With body, Program/Block uses stmts
    init*: Node                # For init, Field init
    update*: Node              # For update
    handler*: Node             # Try catch clause
    finalizer*: Node           # Try finally block
    callee*: Node              # Call/New callee, TaggedTemplate tag

    # Child lists
    stmts*: seq[Node]          # Program, Block, SwitchCase consequent, ClassBody, Array/Object elements, Sequence, Params
    params*: seq[Node]         # Function/Arrow/Method params
    args*: seq[Node]           # Call/New args, Template expressions
    quasis*: seq[string]       # Template cooked strings
    rawQuasis*: seq[string]    # Template raw strings
    specifiers*: seq[Node]     # Import/Export specifiers
    source*: string            # Module import/export source specifier
    sourceText*: string        # Full source text (for Program / Function.prototype.toString)
    fileName*: string          # File name (for Program)

proc newNode*(kind: NodeKind, pos: SourcePos = SourcePos()): Node =
  Node(kind: kind, pos: pos)
