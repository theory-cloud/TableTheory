// Package model provides model registration and metadata management for TableTheory
package model

import (
	"fmt"
	"reflect"
	"sort"
	"strings"
	"sync"

	"github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/naming"
)

const (
	tagValueTrue = "true"
	tagEncrypted = "encrypted"
)

// Registry manages registered models and their metadata
type Registry struct {
	models map[reflect.Type]*Metadata
	tables map[string]*Metadata
	mu     sync.RWMutex
}

// NewRegistry creates a new model registry
func NewRegistry() *Registry {
	return &Registry{
		models: make(map[reflect.Type]*Metadata),
		tables: make(map[string]*Metadata),
	}
}

// Register registers a model and parses its metadata
func (r *Registry) Register(model any) error {
	r.mu.Lock()
	defer r.mu.Unlock()

	modelType := reflect.TypeOf(model)
	if modelType == nil {
		return fmt.Errorf("%w: model cannot be nil", errors.ErrInvalidModel)
	}
	if modelType.Kind() == reflect.Pointer {
		modelType = modelType.Elem()
	}

	if modelType.Kind() != reflect.Struct {
		return fmt.Errorf("%w: model must be a struct", errors.ErrInvalidModel)
	}

	// Check if already registered
	if _, exists := r.models[modelType]; exists {
		return nil // Already registered
	}

	// Parse metadata
	metadata, err := parseMetadata(modelType)
	if err != nil {
		return err
	}

	// Register model
	r.models[modelType] = metadata
	r.tables[metadata.TableName] = metadata

	return nil
}

// GetMetadata retrieves metadata for a model
func (r *Registry) GetMetadata(model any) (*Metadata, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	modelType := reflect.TypeOf(model)
	if modelType == nil {
		return nil, fmt.Errorf("%w: model cannot be nil", errors.ErrInvalidModel)
	}
	if modelType.Kind() == reflect.Pointer {
		modelType = modelType.Elem()
	}

	metadata, exists := r.models[modelType]
	if !exists {
		return nil, fmt.Errorf("%w: model not registered: %s", errors.ErrInvalidModel, modelType.Name())
	}

	return metadata, nil
}

// GetMetadataByTable retrieves metadata by table name
func (r *Registry) GetMetadataByTable(tableName string) (*Metadata, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	metadata, exists := r.tables[tableName]
	if !exists {
		return nil, fmt.Errorf("%w: table not found: %s", errors.ErrTableNotFound, tableName)
	}

	return metadata, nil
}

// Metadata holds all metadata for a model
type Metadata struct {
	Type             reflect.Type
	PrimaryKey       *KeySchema
	Fields           map[string]*FieldMetadata
	FieldsByDBName   map[string]*FieldMetadata
	VersionField     *FieldMetadata
	TTLField         *FieldMetadata
	CreatedAtField   *FieldMetadata
	UpdatedAtField   *FieldMetadata
	TableName        string
	Indexes          []IndexSchema
	Warnings         []string
	WritePolicy      WritePolicy
	NamingConvention naming.Convention
}

// KeySchema represents a primary key or index key schema
type KeySchema struct {
	PartitionKey *FieldMetadata
	SortKey      *FieldMetadata
}

// IndexSchema represents a GSI or LSI schema
type IndexSchema struct {
	Name            string
	Type            IndexType
	PartitionKey    *FieldMetadata
	SortKey         *FieldMetadata
	ProjectionType  string
	ProjectedFields []string
	Sparse          bool
}

// IndexType represents the type of index
type IndexType string

const (
	GlobalSecondaryIndex IndexType = "GSI"
	LocalSecondaryIndex  IndexType = "LSI"
)

// FieldMetadata holds metadata for a single field
type FieldMetadata struct {
	Type        reflect.Type
	IndexInfo   map[string]IndexRole
	Tags        map[string]string
	DBName      string
	Name        string
	IndexPath   []int
	Index       int
	IsPK        bool
	IsEncrypted bool
	IsVersion   bool
	IsTTL       bool
	IsCreatedAt bool
	IsUpdatedAt bool
	IsSet       bool
	OmitEmpty   bool
	IsSK        bool
}

// IndexRole represents a field's role in an index
type IndexRole struct {
	IndexName string
	IsPK      bool
	IsSK      bool
}

// parseMetadata parses model metadata from struct tags
func parseMetadata(modelType reflect.Type) (*Metadata, error) {
	convention := detectNamingConvention(modelType)
	metadata := newMetadata(modelType, resolveTableName(modelType), convention)

	indexMap := make(map[string]*IndexSchema)
	if err := parseFields(modelType, metadata, indexMap, []int{}); err != nil {
		return nil, err
	}

	if metadata.PrimaryKey == nil || metadata.PrimaryKey.PartitionKey == nil {
		return nil, errors.ErrMissingPrimaryKey
	}

	if err := registerIndexes(metadata, indexMap); err != nil {
		return nil, err
	}

	applyIndexProjectionOverrides(modelType, metadata)

	if err := applyWritePolicy(modelType, metadata); err != nil {
		return nil, err
	}

	return metadata, nil
}

func newMetadata(modelType reflect.Type, tableName string, convention naming.Convention) *Metadata {
	return &Metadata{
		Type:             modelType,
		TableName:        tableName,
		NamingConvention: convention,
		WritePolicy:      DefaultWritePolicy(),
		Fields:           make(map[string]*FieldMetadata),
		FieldsByDBName:   make(map[string]*FieldMetadata),
		Indexes:          make([]IndexSchema, 0),
	}
}

func applyWritePolicy(modelType reflect.Type, metadata *Metadata) error {
	policy, ok := writePolicyFromModel(modelType)
	if !ok {
		metadata.WritePolicy = DefaultWritePolicy()
		return nil
	}

	normalized, err := normalizeWritePolicy(policy, metadata)
	if err != nil {
		return err
	}
	metadata.WritePolicy = normalized
	return nil
}

type writePolicyProvider interface {
	WritePolicy() WritePolicy
}

func writePolicyFromModel(modelType reflect.Type) (WritePolicy, bool) {
	if provider, ok := reflect.New(modelType).Elem().Interface().(writePolicyProvider); ok {
		return provider.WritePolicy(), true
	}
	if provider, ok := reflect.New(modelType).Interface().(writePolicyProvider); ok {
		return provider.WritePolicy(), true
	}
	return WritePolicy{}, false
}

func normalizeWritePolicy(policy WritePolicy, metadata *Metadata) (WritePolicy, error) {
	mode := policy.Mode
	if mode == "" {
		mode = WritePolicyModeMutable
	}
	switch mode {
	case WritePolicyModeMutable, WritePolicyModeWriteOnce:
	default:
		return WritePolicy{}, fmt.Errorf("%w: unsupported write_policy.mode %q", errors.ErrInvalidModel, mode)
	}

	protected, err := resolveProtectedAttributes(policy.ProtectedAttributes, metadata)
	if err != nil {
		return WritePolicy{}, err
	}

	return WritePolicy{
		Mode:                mode,
		ProtectedAttributes: protected,
	}, nil
}

func resolveProtectedAttributes(attributes []string, metadata *Metadata) ([]string, error) {
	if len(attributes) == 0 {
		return []string{}, nil
	}

	protected := make(map[string]struct{}, len(attributes))
	for _, attr := range attributes {
		attr = strings.TrimSpace(attr)
		if attr == "" {
			return nil, fmt.Errorf("%w: write_policy protected attributes must be non-empty", errors.ErrInvalidModel)
		}

		// Canonical DynamoDB attribute names are the authoritative namespace for
		// write-policy declarations. Resolving them first means a protected name
		// that is also some other field's Go name still selects the canonical
		// attribute it names, instead of silently protecting the colliding Go
		// field. Go field names remain accepted when no canonical name matches.
		fieldMeta := metadata.FieldsByDBName[attr]
		if fieldMeta == nil {
			fieldMeta = metadata.Fields[attr]
		}
		if fieldMeta == nil {
			return nil, fmt.Errorf("%w: write_policy protected attribute not found: %s", errors.ErrInvalidModel, attr)
		}
		protected[fieldMeta.DBName] = struct{}{}
	}

	resolved := make([]string, 0, len(protected))
	for attr := range protected {
		resolved = append(resolved, attr)
	}
	sort.Strings(resolved)
	return resolved, nil
}

func resolveTableName(modelType reflect.Type) string {
	if name := tableNameFromMethod(reflect.New(modelType).Elem()); name != "" {
		return name
	}
	if name := tableNameFromMethod(reflect.New(modelType)); name != "" {
		return name
	}
	return getTableName(modelType)
}

func tableNameFromMethod(receiver reflect.Value) string {
	method := receiver.MethodByName("TableName")
	if !method.IsValid() {
		return ""
	}
	if method.Type().NumIn() != 0 || method.Type().NumOut() != 1 {
		return ""
	}

	results := method.Call(nil)
	if len(results) == 0 || results[0].Kind() != reflect.String {
		return ""
	}

	return results[0].String()
}

func registerIndexes(metadata *Metadata, indexMap map[string]*IndexSchema) error {
	for _, index := range indexMap {
		if index.Type == LocalSecondaryIndex {
			index.PartitionKey = metadata.PrimaryKey.PartitionKey
		} else if index.PartitionKey == nil {
			return fmt.Errorf("missing partition key for index")
		}

		metadata.Indexes = append(metadata.Indexes, *index)
	}

	return nil
}

type indexProjectionProvider interface {
	TableTheoryIndexProjections() map[string]struct {
		Type   string
		Fields []string
	}
}

func applyIndexProjectionOverrides(modelType reflect.Type, metadata *Metadata) {
	projections, ok := indexProjectionsFromModel(modelType)
	if !ok || len(projections) == 0 {
		return
	}
	for i := range metadata.Indexes {
		projection, ok := projections[metadata.Indexes[i].Name]
		if !ok {
			continue
		}
		metadata.Indexes[i].ProjectionType = strings.TrimSpace(projection.Type)
		metadata.Indexes[i].ProjectedFields = append([]string(nil), projection.Fields...)
		sort.Strings(metadata.Indexes[i].ProjectedFields)
	}
}

func indexProjectionsFromModel(modelType reflect.Type) (map[string]struct {
	Type   string
	Fields []string
}, bool) {
	if provider, ok := reflect.New(modelType).Elem().Interface().(indexProjectionProvider); ok {
		return provider.TableTheoryIndexProjections(), true
	}
	if provider, ok := reflect.New(modelType).Interface().(indexProjectionProvider); ok {
		return provider.TableTheoryIndexProjections(), true
	}
	return nil, false
}

// parseFields recursively parses fields including embedded structs
func parseFields(modelType reflect.Type, metadata *Metadata, indexMap map[string]*IndexSchema, indexPath []int) error {
	for i := 0; i < modelType.NumField(); i++ {
		field := modelType.Field(i)
		currentPath := appendIndexPath(indexPath, i)

		if err := parseField(field, currentPath, metadata, indexMap); err != nil {
			return err
		}
	}

	return nil
}

func appendIndexPath(indexPath []int, index int) []int {
	currentPath := make([]int, len(indexPath)+1)
	copy(currentPath, indexPath)
	currentPath[len(indexPath)] = index
	return currentPath
}

func parseField(field reflect.StructField, indexPath []int, metadata *Metadata, indexMap map[string]*IndexSchema) error {
	if !field.IsExported() {
		return nil
	}

	if isEmbeddedStruct(field) {
		if hasAnonymousEmbedExclusionTag(field) {
			// An exclusion tag on an anonymous embedded container suppresses the
			// entire promoted subtree, matching the field-plan marshal/unmarshal
			// paths, so its fields are neither written nor read.
			return nil
		}
		return parseFields(field.Type, metadata, indexMap, indexPath)
	}

	fieldMeta, err := parseFieldMetadata(field, indexPath, metadata.NamingConvention)
	if err != nil {
		return fmt.Errorf("field %s validation failed: %w", field.Name, err)
	}
	if fieldMeta == nil {
		return nil
	}

	if fieldMeta.IsEncrypted {
		if fieldMeta.IsPK || fieldMeta.IsSK || len(fieldMeta.IndexInfo) > 0 {
			return fmt.Errorf(
				"%w: field %s: encrypted fields cannot be used as primary or index keys",
				errors.ErrInvalidTag,
				fieldMeta.Name,
			)
		}
	}

	if err := registerField(metadata, fieldMeta); err != nil {
		return err
	}

	if err := applyKeyFields(metadata, fieldMeta); err != nil {
		return err
	}

	applySpecialFields(metadata, fieldMeta)
	return applyFieldIndexes(metadata, fieldMeta, indexMap)
}

func (m *Metadata) addWarning(warning string) {
	if m == nil || warning == "" {
		return
	}
	for _, existing := range m.Warnings {
		if existing == warning {
			return
		}
	}
	m.Warnings = append(m.Warnings, warning)
}

func isEmbeddedStruct(field reflect.StructField) bool {
	return field.Anonymous && field.Type.Kind() == reflect.Struct
}

// hasAnonymousEmbedExclusionTag reports whether an anonymous embedded struct
// carries an exclusion tag. Either a theorydb or json "-" tag excludes the whole
// promoted subtree, so the container's fields must not enter model metadata.
func hasAnonymousEmbedExclusionTag(field reflect.StructField) bool {
	return field.Tag.Get("theorydb") == "-" || field.Tag.Get("json") == "-"
}

func registerField(metadata *Metadata, fieldMeta *FieldMetadata) error {
	if existing := metadata.FieldsByDBName[fieldMeta.DBName]; existing != nil {
		cause := errors.ErrInvalidModel
		if existing.IsPK || existing.IsSK || fieldMeta.IsPK || fieldMeta.IsSK {
			cause = errors.ErrDuplicatePrimaryKey
		}

		// Go-only: Python dataclass inheritance collapses same-name fields
		// deterministically by MRO. Go embedding leaves distinct tagged fields
		// with the same Go name for TableTheory to resolve.
		if existing.Name == fieldMeta.Name &&
			(len(existing.IndexPath) > 1 || len(fieldMeta.IndexPath) > 1) {
			return fmt.Errorf(
				"%w: duplicate tagged Go field name %q mapped to database attribute %q in a model with embedded structs is not supported; TableTheory may persist and read a different field than the consumer's Go code addresses",
				cause,
				fieldMeta.Name,
				fieldMeta.DBName,
			)
		}

		return fmt.Errorf(
			"%w: duplicate database attribute name %q for fields %s and %s",
			cause,
			fieldMeta.DBName,
			existing.Name,
			fieldMeta.Name,
		)
	}
	metadata.Fields[fieldMeta.Name] = fieldMeta
	metadata.FieldsByDBName[fieldMeta.DBName] = fieldMeta
	return nil
}

func applyKeyFields(metadata *Metadata, fieldMeta *FieldMetadata) error {
	if fieldMeta.IsPK {
		if metadata.PrimaryKey == nil {
			metadata.PrimaryKey = &KeySchema{}
		}
		if metadata.PrimaryKey.PartitionKey != nil {
			return fmt.Errorf("duplicate primary key definition: %w", errors.ErrDuplicatePrimaryKey)
		}
		metadata.PrimaryKey.PartitionKey = fieldMeta
	}

	if fieldMeta.IsSK {
		if metadata.PrimaryKey == nil {
			metadata.PrimaryKey = &KeySchema{}
		}
		if metadata.PrimaryKey.SortKey != nil {
			return fmt.Errorf("duplicate sort key definition")
		}
		metadata.PrimaryKey.SortKey = fieldMeta
	}

	return nil
}

func applySpecialFields(metadata *Metadata, fieldMeta *FieldMetadata) {
	if fieldMeta.IsVersion {
		metadata.VersionField = fieldMeta
	}
	if fieldMeta.IsTTL {
		metadata.TTLField = fieldMeta
	}
	if fieldMeta.IsCreatedAt {
		metadata.CreatedAtField = fieldMeta
	}
	if fieldMeta.IsUpdatedAt {
		metadata.UpdatedAtField = fieldMeta
	}
	warnImplicitLifecycleName(metadata, fieldMeta)
}

func applyFieldIndexes(metadata *Metadata, fieldMeta *FieldMetadata, indexMap map[string]*IndexSchema) error {
	for indexName, role := range fieldMeta.IndexInfo {
		if _, explicitLSI := fieldMeta.Tags["lsi:"+indexName]; !explicitLSI && determineIndexType(indexName) == LocalSecondaryIndex {
			metadata.addWarning(fmt.Sprintf(
				"field %s uses legacy LSI prefix inference for index %q; prefer theorydb:\"lsi:%s\"",
				fieldMeta.Name,
				indexName,
				indexName,
			))
		}
		index := getOrCreateIndexSchema(fieldMeta, indexName, indexMap)

		if role.IsPK {
			if index.PartitionKey != nil {
				return fmt.Errorf("duplicate partition key for index %s", indexName)
			}
			index.PartitionKey = fieldMeta
		}
		if role.IsSK {
			if index.SortKey != nil {
				return fmt.Errorf("duplicate sort key for index %s", indexName)
			}
			index.SortKey = fieldMeta
		}
	}

	return nil
}

func getOrCreateIndexSchema(fieldMeta *FieldMetadata, indexName string, indexMap map[string]*IndexSchema) *IndexSchema {
	index, exists := indexMap[indexName]
	if exists {
		return index
	}

	indexType := determineIndexType(indexName)
	if _, isLSI := fieldMeta.Tags["lsi:"+indexName]; isLSI {
		indexType = LocalSecondaryIndex
	}

	index = &IndexSchema{
		Name: indexName,
		Type: indexType,
	}
	indexMap[indexName] = index
	return index
}

// parseFieldMetadata parses metadata for a single field
func parseFieldMetadata(field reflect.StructField, indexPath []int, convention naming.Convention) (*FieldMetadata, error) {
	dbName, skip := naming.ResolveAttrNameWithConvention(field, convention)
	if skip {
		return nil, nil
	}

	meta := &FieldMetadata{
		Name:      field.Name,
		Type:      field.Type,
		DBName:    dbName,
		Index:     indexPath[len(indexPath)-1], // Keep for backward compatibility
		IndexPath: indexPath,
		Tags:      make(map[string]string),
		IndexInfo: make(map[string]IndexRole),
	}

	tag := field.Tag.Get("theorydb")
	if tag == "" {
		return meta, nil
	}

	if err := parseTheorydbTag(meta, tag); err != nil {
		return nil, err
	}

	if resolvedName, resolvedSkip := naming.ResolveAttrNameWithConvention(field, convention); resolvedSkip {
		return nil, nil
	} else if resolvedName != "" {
		meta.DBName = resolvedName
	}

	// Validate field type for special tags
	if err := validateFieldType(meta); err != nil {
		return nil, err
	}

	if err := naming.ValidateAttrName(meta.DBName, convention); err != nil {
		return nil, fmt.Errorf("%w: %v", errors.ErrInvalidTag, err)
	}

	return meta, nil
}

// lifecycleNameNoLongerManages reports whether a field only looks like a
// managed lifecycle timestamp: a time.Time field whose name matches the old
// inference rule but which carries no explicit `created_at`/`updated_at` tag.
//
// Inference from the field name was removed because it silently rewrote
// consumer data. A model that genuinely wants managed timestamps opts in with
// the tag; a model that owns a column called CreatedAt keeps it.
func lifecycleNameNoLongerManages(fieldMeta *FieldMetadata) string {
	if fieldMeta == nil || fieldMeta.IsCreatedAt || fieldMeta.IsUpdatedAt {
		return ""
	}
	if !isTimeField(fieldMeta.Type) {
		return ""
	}
	switch {
	case strings.EqualFold(fieldMeta.Name, "CreatedAt"):
		return "created_at"
	case strings.EqualFold(fieldMeta.Name, "UpdatedAt"):
		return "updated_at"
	default:
		return ""
	}
}

// warnImplicitLifecycleName records, for every model that relied on name-based
// inference, the exact tag that restores the removed behavior on
// metadata.Warnings. The warning is the migration signal: nothing about the
// field's persistence changes silently, because the model can read why.
func warnImplicitLifecycleName(metadata *Metadata, fieldMeta *FieldMetadata) {
	role := lifecycleNameNoLongerManages(fieldMeta)
	if role == "" {
		return
	}
	metadata.addWarning(fmt.Sprintf(
		"field %s is no longer an implicitly managed %s timestamp; add theorydb:%q (or rename the field) to opt in",
		fieldMeta.Name,
		role,
		role,
	))
}

func isTimeField(fieldType reflect.Type) bool {
	return fieldType.Kind() == reflect.Struct &&
		fieldType.PkgPath() == "time" &&
		fieldType.Name() == "Time"
}

func parseTheorydbTag(meta *FieldMetadata, tag string) error {
	parts := splitTags(tag)
	for _, part := range parts {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}

		if err := applyTagPart(meta, part); err != nil {
			return err
		}
	}

	return nil
}

func applyTagPart(meta *FieldMetadata, part string) error {
	if colonIdx := strings.Index(part, ":"); colonIdx > 0 {
		key := part[:colonIdx]
		value := strings.TrimSpace(part[colonIdx+1:])
		return applyKeyValueTag(meta, key, value)
	}
	return applySimpleTag(meta, part)
}

func applyKeyValueTag(meta *FieldMetadata, key, value string) error {
	switch key {
	case "attr":
		// A present-but-empty override is malformed. It must fail here, before
		// naming-convention resolution can replace the empty value with an
		// inferred name and register the model under an unintended attribute.
		if value == "" {
			return fmt.Errorf("%w: attr: requires a non-empty attribute name", errors.ErrInvalidTag)
		}
		meta.DBName = value
		return nil
	case "index":
		return parseIndexTag(meta, value)
	case "lsi":
		return parseLSITag(meta, value)
	case "project":
		meta.Tags["project"] = value
		return nil
	case tagEncrypted:
		meta.Tags[tagEncrypted] = value
		meta.IsEncrypted = true
		return nil
	default:
		meta.Tags[key] = value
		return nil
	}
}

func applySimpleTag(meta *FieldMetadata, tag string) error {
	switch tag {
	case "pk":
		meta.IsPK = true
		return nil
	case "sk":
		meta.IsSK = true
		return nil
	case "version":
		meta.IsVersion = true
		return nil
	case "ttl":
		meta.IsTTL = true
		return nil
	case "created_at":
		meta.IsCreatedAt = true
		return nil
	case "updated_at":
		meta.IsUpdatedAt = true
		return nil
	case "set":
		meta.IsSet = true
		return nil
	case "omitempty":
		meta.OmitEmpty = true
		return nil
	case "binary", "json", tagEncrypted:
		meta.Tags[tag] = tagValueTrue
		if tag == tagEncrypted {
			meta.IsEncrypted = true
		}
		return nil
	default:
		return fmt.Errorf("%w: unknown tag '%s'", errors.ErrInvalidTag, tag)
	}
}

func parseLSITag(meta *FieldMetadata, value string) error {
	lsiParts := strings.Split(value, ",")
	indexName := strings.TrimSpace(lsiParts[0])

	role := IndexRole{IndexName: indexName}

	if len(lsiParts) == 1 {
		role.IsSK = true
	} else {
		for i := 1; i < len(lsiParts); i++ {
			modifier := strings.TrimSpace(lsiParts[i])
			switch modifier {
			case "sk":
				role.IsSK = true
			default:
				return fmt.Errorf("%w: unknown lsi tag modifier '%s'", errors.ErrInvalidTag, modifier)
			}
		}
	}

	meta.IndexInfo[indexName] = role
	meta.Tags["lsi:"+indexName] = tagValueTrue
	return nil
}

// parseIndexTag parses an index tag value
func parseIndexTag(meta *FieldMetadata, value string) error {
	parts := strings.Split(value, ",")
	indexName := strings.TrimSpace(parts[0])

	role := IndexRole{IndexName: indexName}

	// Default behavior: field is partition key if no role specified
	if len(parts) == 1 {
		role.IsPK = true
	} else {
		for i := 1; i < len(parts); i++ {
			part := strings.TrimSpace(parts[i])
			if part == "" {
				continue // Skip empty parts
			}
			switch part {
			case "pk":
				role.IsPK = true
			case "sk":
				role.IsSK = true
			case "sparse":
				meta.Tags["sparse:"+indexName] = tagValueTrue
			default:
				return fmt.Errorf("%w: unknown index tag modifier '%s'", errors.ErrInvalidTag, part)
			}
		}
	}

	meta.IndexInfo[indexName] = role
	return nil
}

// validateFieldType validates field type against tag requirements
func validateFieldType(meta *FieldMetadata) error {
	// Validate version field
	if meta.IsVersion {
		switch meta.Type.Kind() {
		case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64,
			reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
			// Valid numeric types
		default:
			return fmt.Errorf("%w: version field must be numeric", errors.ErrInvalidTag)
		}
	}

	// Validate TTL field
	if meta.IsTTL {
		switch meta.Type.Kind() {
		case reflect.Int64, reflect.Uint64:
			// Valid TTL types
		default:
			return fmt.Errorf("%w: ttl field must be int64 or uint64", errors.ErrInvalidTag)
		}
	}

	// Validate set tag
	if meta.IsSet && meta.Type.Kind() != reflect.Slice {
		return fmt.Errorf("%w: set tag can only be used on slice types", errors.ErrInvalidTag)
	}

	// Validate created_at and updated_at
	if meta.IsCreatedAt || meta.IsUpdatedAt {
		if meta.Type.String() != "time.Time" {
			return fmt.Errorf("%w: created_at/updated_at fields must be time.Time", errors.ErrInvalidTag)
		}
	}

	return nil
}

// getTableName derives the table name from the model type
func getTableName(modelType reflect.Type) string {
	name := modelType.Name()
	// Convert to plural form (simple version)
	if strings.HasSuffix(name, "s") {
		return name + "es"
	}
	if strings.HasSuffix(name, "y") {
		return name[:len(name)-1] + "ies"
	}
	return name + "s"
}

// determineIndexType determines if an index is GSI or LSI based on naming convention
func determineIndexType(indexName string) IndexType {
	if strings.HasPrefix(indexName, "lsi-") || strings.HasPrefix(indexName, "lsi_") {
		return LocalSecondaryIndex
	}
	return GlobalSecondaryIndex
}

// splitTags splits struct tags while keeping index/LSI modifiers attached to the index tag
func splitTags(tag string) []string {
	tokens := strings.Split(tag, ",")
	parts := make([]string, 0, len(tokens))

	var current strings.Builder
	inIndexClause := false

	flushCurrent := func() {
		if current.Len() == 0 {
			return
		}
		parts = append(parts, current.String())
		current.Reset()
		inIndexClause = false
	}

	for _, raw := range tokens {
		part := strings.TrimSpace(raw)
		if part == "" {
			continue
		}

		if inIndexClause {
			if isIndexModifier(part) {
				current.WriteString(",")
				current.WriteString(part)
				continue
			}
			flushCurrent()
		}

		if strings.HasPrefix(part, "index:") || strings.HasPrefix(part, "lsi:") {
			inIndexClause = true
			current.WriteString(part)
			continue
		}

		parts = append(parts, part)
	}

	flushCurrent()

	return parts
}

// detectNamingConvention scans struct fields for a naming convention tag.
// It looks for a field (typically blank identifier _) with tag `theorydb:"naming:snake_case"`.
// Returns CamelCase (default) if no naming tag is found.
func detectNamingConvention(modelType reflect.Type) naming.Convention {
	for i := 0; i < modelType.NumField(); i++ {
		field := modelType.Field(i)
		tag := field.Tag.Get("theorydb")

		if tag == "" {
			continue
		}

		// Look for naming:snake_case or naming:camel_case
		parts := strings.Split(tag, ",")
		for _, part := range parts {
			part = strings.TrimSpace(part)
			if strings.HasPrefix(part, "naming:") {
				convention := strings.TrimPrefix(part, "naming:")
				switch convention {
				case "snake_case":
					return naming.SnakeCase
				case "camel_case", "camelCase":
					return naming.CamelCase
				case "pascal_case", "pascalCase":
					return naming.PascalCase
				case "dynamorm", "legacy_dynamorm", "legacyDynamORM":
					return naming.DynamORM
				}
			}
		}
	}

	// Default to CamelCase
	return naming.CamelCase
}

// isIndexModifier returns true if the token belongs to the current index/LSI clause
func isIndexModifier(token string) bool {
	switch token {
	case "pk", "sk", "sparse":
		return true
	default:
		return false
	}
}
